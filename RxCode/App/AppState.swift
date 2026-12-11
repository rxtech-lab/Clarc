import Foundation
import os
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

@Observable
@MainActor
final class AppState: IDEToolHandling {
    // MARK: - Logger

    let logger = Logger(subsystem: "com.claudework", category: "AppState")

    // MARK: - Projects (shared)

    /// Process-global services shared across all workspace windows.
    let core: AppCore
    var workspaceRegistry: WorkspaceRegistry { core.workspaceRegistry }

    var workspaces: [AppWorkspace] = [.personal]
    var activeWorkspace: AppWorkspace = .personal
    var workspaceDefaults = WorkspaceDefaults(workspaceID: AppWorkspace.personalID)

    var projects: [Project] = [] {
        didSet { scheduleDesktopWidgetUpdate() }
    }
    @ObservationIgnored var projectPromptSaveTask: Task<Void, Never>?
    @ObservationIgnored var projectChatPreferencesSaveTask: Task<Void, Never>?

    // MARK: - Per-Session State (shared — managed independently by session ID regardless of window)

    /// Shared across windows so each plan has at most one active debate.
    @ObservationIgnored var creatingMobileDebates: Set<UUID> = []
    @ObservationIgnored var codingPlanRooms: [UUID: CodingPlanRoom] = [:]
    /// Plan thread IDs with a debate turn running. Observable so sidebar rows show progress.
    var debatingCodingPlanIDs: Set<String> = []

    /// Independent state for all active sessions. Key: sessionId
    /// `internal` (not private) — read access required from WindowState / extensions
    ///
    /// Every mutation here — down to a single text-delta flush — invalidates
    /// every view that read this dictionary. Views that only need per-session
    /// status (sidebar rows, menu bar, toolbar) must read `sessionActivity`
    /// instead; see `AppState+SessionActivity.swift`.
    var sessionStates: [String: SessionStreamState] = [:] {
        didSet { sessionStatesDidChange() }
    }

    /// Coarse, equality-gated projection of `sessionStates` (streaming flag,
    /// unchecked-completion flag, live todos). Only published when a value
    /// actually changes, so views reading it don't re-render per stream event.
    var sessionActivity: [String: SessionActivity] = [:]
    /// Only sessions with a visible computer-use preview contribute to this projection.
    var computerUseWindowsBySession: [String: [ComputerUseMonitorWindow]] = [:]
    /// Mounted chat views in a key window, keyed by view so a disappearing chat only removes itself.
    @ObservationIgnored var viewedChatSessions: [UUID: String] = [:]

    @ObservationIgnored var sessionActivityTodoFingerprints: [String: SessionActivity.TodoFingerprint] = [:]
    @ObservationIgnored var sessionActivityTodoRefreshRequested = false
    @ObservationIgnored var sessionActivityTodoRefreshTask: Task<Void, Never>?

    /// Maps a stale session id (a `pending-...` placeholder, or a sid that was
    /// advanced by `compact_boundary`) to the current sid it was swapped to.
    /// Lets long-running async tasks (LLM title generation) resolve the current
    /// id after the swap that happens mid-stream in `processStream`.
    var sessionIdRedirect: [String: String] = [:] {
        didSet {
            attentionSessionIDsByProject = nil
            cachedTaskLinkedSessions = nil
            taskSessionIndexes.removeAll(keepingCapacity: true)
            if briefingPlans.contains(where: { !$0.linkedImplementationIDs.isEmpty }) {
                scheduleBriefingPlansRefresh()
            }
        }
    }

    /// Callers waiting for `pending-<streamId>` to be replaced by the CLI's
    /// real `session_id` on the first `.system` event. The cross-project MCP
    /// send (`ide__send_to_thread`) holds the JSON-RPC reply until the real
    /// id is known so the sender's agent never sees a `pending-…` thread id.
    var sessionIdRenameWaiters: [String: SessionRenameWaiter] = [:]

    // MARK: - Stream Completion Tracking (cross-project MCP)

    /// Result of a finished stream. Used by `ide__send_to_thread` to surface
    /// the assistant's reply back through the MCP tool call.
    struct StreamCompletion: Sendable {
        let sessionId: String
        let assistantText: String
        let error: String?
        let isFinal: Bool
    }

    /// Completed streams whose owners (callers of `awaitStreamCompletion`)
    /// have not yet picked up the result. Keyed by `streamId`.
    var pendingStreamCompletions: [UUID: StreamCompletion] = [:]

    /// Streams that have already recorded a completion. This makes completion
    /// handoff genuinely idempotent even when the first record resumed a waiter
    /// immediately and therefore left no entry in `pendingStreamCompletions`.
    var recordedStreamCompletionIds: Set<UUID> = []

    /// Streams whose `ide__send_to_thread` waiter was already resumed with
    /// first assistant text. Their eventual final completion should not be
    /// parked because the MCP caller has already returned.
    var streamPartialResponseDeliveredIds: Set<UUID> = []

    /// Active callers waiting for a stream's completion. Resumed directly by
    /// `recordStreamCompletion` so the cross-project MCP handler doesn't sit
    /// in a polling loop on MainActor (which starves the target project's
    /// `processStream` and freezes its thread until the sender is cancelled).
    var streamCompletionWaiters: [UUID: StreamCompletionWaiter] = [:]

    /// Optional per-stream log prefix for diagnostic flows. Used by
    /// `ide__send_to_thread` so target-stream phase logs can be captured with
    /// the same predicate as the MCP handoff logs.
    var streamDebugLogPrefixes: [UUID: String] = [:]

    // MARK: - Session Summaries (shared — lightweight metadata for all projects)

    var allSessionSummaries: [ChatSession.Summary] = [] {
        didSet {
            attentionSessionIDsByProject = nil
            cachedTaskLinkedSessions = nil
            scheduleDesktopWidgetUpdate()
        }
    }

    @ObservationIgnored var cachedTaskLinkedSessions: TaskLinkedSessionIndex?
    @ObservationIgnored var attentionSessionIDsByProject: [UUID: Set<String>]?

    /// Invalidates visible file-change views after recorded edits change.
    var threadFileEditsRevision = 0
    @ObservationIgnored var threadDiffLoads: [ThreadFileEditsLoadID: Task<[FileEditSummary], Never>] = [:]

    /// Keeps file-change and commit indicators in memory for sidebar rows.
    var threadFileEditPresence: [String: ThreadFileEditPresence] = [:]

    /// Persisted todo progress by session id. Loaded once at launch and updated
    /// per session as progress changes.
    var todoProgressBySession: [String: ChatTodoProgress] = [:]

    /// Bumped each time a custom context-menu item is created, edited, toggled,
    /// or removed (`CustomMenuItemRecord` in SwiftData). The sidebar's project /
    /// thread context menus read this when building `hookMenuItems` so SwiftUI
    /// re-runs the `customMenuItems(...)` fetch and the new item appears without
    /// an app restart.
    var customMenuItemsRevision: Int = 0

    var hiddenDefaultContextMenuActionIDs: Set<String> = [] {
        didSet { persistHiddenDefaultContextMenuActions() }
    }

    /// Enabled custom menu rows, cached per `customMenuItemsRevision`. Menu
    /// content is built eagerly inside row `body`s, so without this every
    /// sidebar re-render ran a SwiftData fetch per project/thread row.
    @ObservationIgnored var customMenuItemsCache: (revision: Int, rows: [CustomMenuItemRecord])?

    /// Compiles + runs user-authored Swift "show condition" scripts for custom
    /// menu items. Shared across windows; results land in `menuConditionResults`.
    let menuConditionEvaluator = CustomMenuConditionEvaluator()
    /// Cached condition results keyed by `menuConditionKey(...)`. The synchronous
    /// menu builder reads this; a cache miss shows the item and kicks off an async
    /// evaluation that fills the cache and bumps `customMenuItemsRevision`.
    var menuConditionResults: [String: Bool] = [:]
    /// Keys with an evaluation currently in flight, so repeated menu opens don't
    /// spawn duplicate evaluators before the first result lands.
    var menuConditionInFlight: Set<String> = []

    /// Compiles + runs agent-written Swift view filters (`TaskFilterScript`).
    let taskFilterEvaluator = TaskFilterScriptEvaluator()

    /// Pending permissions for this workspace, including when no chat window is open.
    var mobilePendingRequests: [String: PermissionRequest] = [:] {
        didSet {
            let resolved = Set(oldValue.keys).subtracting(mobilePendingRequests.keys)
            if !resolved.isEmpty { assignmentPromptsResolved(resolved) }
        }
    }
    @ObservationIgnored private var permissionRequestTask: Task<Void, Never>?

    // MARK: - Theme

    var selectedTheme: AppTheme = .rxcode {
        didSet {
            workspaceDefaults.set(selectedTheme.rawValue, for: "selectedTheme")
            ThemeStore.shared.current = selectedTheme
            themeRevision += 1
        }
    }

    /// Incrementing causes NavigationSplitView to rebuild and immediately apply theme colors
    var themeRevision: Int = 0

    // MARK: - Font Size

    var fontSizeAdjustment: Int = 0 {
        didSet {
            workspaceDefaults.set(fontSizeAdjustment, for: "fontSizeAdjustment")
            ThemeStore.shared.fontSizeAdjustment = fontSizeAdjustment
            themeRevision += 1
        }
    }

    var messageFontSizeAdjustment: Int = 0 {
        didSet {
            workspaceDefaults.set(messageFontSizeAdjustment, for: "messageFontSizeAdjustment")
            ThemeStore.shared.messageFontSizeAdjustment = messageFontSizeAdjustment
            themeRevision += 1
        }
    }

    var selectedModel: String = "opus" {
        didSet { workspaceDefaults.set(selectedModel, for: "selectedModel") }
    }

    var selectedAgentProvider: AgentProvider = .claudeCode {
        didSet { workspaceDefaults.set(selectedAgentProvider.rawValue, for: "selectedAgentProvider") }
    }

    var globalChatLastAgentProvider: AgentProvider? {
        didSet { workspaceDefaults.set(globalChatLastAgentProvider?.rawValue, for: "globalChatLastAgentProvider") }
    }

    var globalChatLastModel: String? {
        didSet { workspaceDefaults.set(globalChatLastModel, for: "globalChatLastModel") }
    }

    var globalChatEffortsByModel: [String: String] = [:] {
        didSet { workspaceDefaults.set(globalChatEffortsByModel, for: "globalChatEffortsByModel") }
    }

    var claudeModels: [AgentModel] = []
    var codexModels: [AgentModel] = []
    var flowcyModels: [AgentModel]?
    var flowcyModelAccountID: String?
    var flowcyModelRequestID: UUID?
    var flowcyModelError: String?

    // MARK: - ACP

    /// User-installed ACP clients. Loaded from disk on init.
    var acpClients: [ACPClientSpec] = [] {
        didSet { scheduleDesktopWidgetUpdate() }
    }
    /// Cached registry from `cdn.agentclientprotocol.com`. Refreshed hourly.
    var acpRegistry: ACPRegistry?
    var acpRegistryLoading: Bool = false

    // MARK: - Scheduled Tasks

    /// Cron-scheduled prompts across every project. Loaded from disk on init.
    var scheduledTasks: [ScheduledTask] = []
    /// Past and in-flight runs of every scheduled task, newest first.
    var scheduledTaskRuns: [ScheduledTaskRun] = []
    /// Agent-proposed scheduled tasks awaiting the user's confirmation, oldest
    /// first. `MainView` presents the first as a sheet.
    var scheduledTaskProposals: [ScheduledTask] = []
    /// Resumes the `ide__create_scheduled_task` call waiting on each proposal,
    /// keyed by proposal id.
    @ObservationIgnored var scheduledTaskProposalContinuations: [UUID: CheckedContinuation<ScheduledTask?, Never>] = [:]
    /// Agent confirmation sheets and UI dialogs awaiting the user (see `AgentPromptState`).
    var agentPrompts = AgentPromptState()
    /// The loop that fires scheduled tasks when their cron schedule comes due.
    @ObservationIgnored var scheduledTaskTimer: Task<Void, Never>?
    @ObservationIgnored var scheduledPetChecksInFlight: Set<UUID> = []
    @ObservationIgnored var scheduledTaskPersistenceTask: Task<Void, Error>?
    @ObservationIgnored weak var scheduledPetReportReceiver: PetController?

    // MARK: - Agents

    /// Personal agents of this workspace (Agents tab). Loaded from disk on init.
    var agentProfiles: [AgentProfile] = []
    /// Memory notes of every agent, newest first.
    var agentMemoryNotes: [AgentMemoryNote] = []
    /// Subagents, background tasks and scheduled runs of every agent, newest first.
    var agentJobs: [AgentJob] = []
    /// What paired phones may do with the screen. Persisted per workspace.
    let screenShareService = ScreenShareService()
    var agentRemoteAccess = AgentRemoteAccessPolicy()
    /// Agent ids with a computer-use tool call in flight, with the call count.
    var agentComputerUseActivity: [UUID: Int] = [:]
    @ObservationIgnored var agentHubStoreInstance: AgentHubStore?
    /// Running work of each active job, so it can be cancelled.
    @ObservationIgnored var agentJobTasks: [UUID: Task<Void, Never>] = [:]
    /// Running shell jobs, so cancel can stop the process.
    @ObservationIgnored var agentShellRuns: [UUID: BackgroundShellRun] = [:]
    /// Agent owning each session key seen in a preflight, kept across renames.
    @ObservationIgnored var agentSessionOwners: [String: UUID] = [:]
    @ObservationIgnored var pendingAgentPhotoMessages: Set<UUID> = []
    @ObservationIgnored var agentPhotoUploader: (@Sendable (Data) async throws -> AgentPhotoReference)?
    @ObservationIgnored var agentHubBroadcastTask: Task<Void, Never>?
    @ObservationIgnored var agentHubPersistenceTask: Task<Void, Never>?
    var agentHubLoaded = false
    @ObservationIgnored var agentHubSaveRevision = 0
    @ObservationIgnored var agentHubSavedRevision = 0
    /// Agents whose deletion is in progress; nothing is delivered to them.
    @ObservationIgnored var agentsClearingMessages: Set<UUID> = []
    @ObservationIgnored var agentsBeingDeleted: Set<UUID> = []
    /// Hooks agents can follow, and the events waiting for them.
    @ObservationIgnored var agentHookCenter = AgentHookCenter()
    /// The registered hooks, as the Events screens list them.
    var agentHookCatalog: [AgentHookInfo] = []
    @ObservationIgnored var agentHookSubscriptionTokens: [AgentHookSubscriptionKey: UUID] = [:]
    @ObservationIgnored var agentHooksWithdrawnBeforeLoad: Set<String> = []
    /// Job reports being handed to their owner right now.
    @ObservationIgnored var agentJobReportsInFlight: Set<UUID> = []
    /// Deliveries being handed to a worker thread right now.
    @ObservationIgnored var assignmentDispatchesInFlight: Set<UUID> = []
    /// Assigned turns the user or the main agent stopped, until they are settled.
    @ObservationIgnored var stoppedAssignmentTurns: Set<UUID> = []
    /// Helper reports being handed to their main agent right now.
    @ObservationIgnored var agentReportsInFlight: Set<UUID> = []
    /// Running turns that read a message RxCode wrote, not one from the user.
    @ObservationIgnored var agentReportTurns: Set<UUID> = []
    /// Turns that used the one contact their report allows.
    @ObservationIgnored var agentContactedTurns: Set<UUID> = []
    /// Cancels the fallback alert of each pending approval.
    @ObservationIgnored var agentApprovalTimers: [String: @MainActor () -> Void] = [:]
    /// Prompts of unassigned subagent turns already passed to their main agent.
    @ObservationIgnored var relayedHelperPromptIDs: Set<String> = []
    /// Messages to agents that haven't been read yet. Persisted.
    @ObservationIgnored var agentMessageBatches: [AgentMessageBatch] = []
    @ObservationIgnored var agentIntakeTail: [UUID: Task<String, Error>] = [:]
    /// Messages received and still being prepared, by agent.
    @ObservationIgnored var agentIntakeArrivals: [UUID: [UUID: Date]] = [:]
    @ObservationIgnored var agentIntakeTimers: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored var agentBatchDeliveries: Set<UUID> = []
    @ObservationIgnored var agentIntakeClock: any AgentHookClock = SystemAgentHookClock()
    /// The desktop clock that orders messages. Replaced together with the clock above in tests.
    @ObservationIgnored var agentIntakeNow: @MainActor () -> Date = { .now }
    @ObservationIgnored var calendarAvailability: any CalendarAvailabilityChecking = MacCalendarAvailability.shared
    /// New threads that opt out of hooks, until their saved flag takes over.
    @ObservationIgnored var threadsCreatedWithoutHooks: Set<String> = []

    /// Selected default ACP client id (when `selectedAgentProvider == .acp`).
    var selectedACPClientId: String = "" {
        didSet { workspaceDefaults.set(selectedACPClientId, for: "selectedACPClientId") }
    }

    var selectedEffort: String = "auto" {
        didSet { workspaceDefaults.set(selectedEffort, for: "selectedEffort") }
    }

    // MARK: - Summarization

    var summarizationProvider: SummarizationProvider = .selectedClient {
        didSet { workspaceDefaults.set(summarizationProvider.rawValue, for: "summarizationProvider") }
    }

    var openAISummarizationEndpoint: String = AppState.defaultOpenAISummarizationEndpoint {
        didSet { workspaceDefaults.set(openAISummarizationEndpoint, for: "openAISummarizationEndpoint") }
    }

    var openAISummarizationAPIKey: String = "" {
        didSet {
            guard !AppSupport.isTestProcess else { return }
            let trimmed = openAISummarizationAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                if trimmed.isEmpty {
                    try KeychainHelper.delete(
                        service: AppState.openAISummarizationKeychainService,
                        account: activeWorkspace.openAISummarizationKeychainAccount
                    )
                } else if let data = trimmed.data(using: .utf8) {
                    try KeychainHelper.save(
                        data,
                        service: AppState.openAISummarizationKeychainService,
                        account: activeWorkspace.openAISummarizationKeychainAccount
                    )
                }
            } catch {
                logger.warning("Failed to update OpenAI summarization API key: \(error.localizedDescription)")
            }
        }
    }

    var openAISummarizationModel: String = "" {
        didSet { workspaceDefaults.set(openAISummarizationModel, for: "openAISummarizationModel") }
    }

    /// Last PR drafting model for this workspace. An empty key uses the
    /// summarization settings.
    var pullRequestModelKey: String = "" {
        didSet { workspaceDefaults.set(pullRequestModelKey, for: "pullRequestModelKey") }
    }

    /// An empty key uses the workspace's summarization settings for commit messages.
    var commitMessageModelKey = "" {
        didSet { workspaceDefaults.set(commitMessageModelKey, for: "commitMessageModelKey") }
    }

    /// An empty key uses the project's default coding model for branch names.
    var branchNameModelKey = "" {
        didSet { workspaceDefaults.set(branchNameModelKey, for: "branchNameModelKey") }
    }

    var openAISummarizationModels: [String] = []
    var openAISummarizationModelsError: String?
    var isLoadingOpenAISummarizationModels = false
    var threadSummaryRevision = 0
    var branchBriefingRevision = 0
    /// Bumped whenever a finished turn is folded into the persisted usage
    /// buckets, so the briefing statistics panel re-reads its summary.
    let usagePlugins = UsagePluginState()
    var usageStatsRevision = 0
    /// Bumped when a usage-limit sample or task cost is persisted, so the
    /// briefing usage-limit panel re-reads its history.
    var rateLimitHistoryRevision = 0
    /// Agent-written document briefings from `briefingStore`, newest first.
    /// Loaded lazily by the briefing tab via `reloadBriefingDocuments()`.
    var briefingDocuments: [BriefingDocument] = []
    var briefingPlans: [CodingPlanActivity] = []
    @ObservationIgnored var briefingPlansRefresh: Task<Void, Never>?
    /// Settings for sending published briefings as Autopilot notifications,
    /// mirrored from `notificationStore`.
    var briefingNotificationSettings = BriefingNotificationSettings()
    /// Briefings whose notification is being decided or sent, so a quick
    /// re-publish doesn't start a second attempt.
    @ObservationIgnored var briefingNotificationsInFlight: Set<UUID> = []
    /// Scheduled runs started this launch that handle their own notification,
    /// keyed by the session key the run opened.
    @ObservationIgnored var scheduledRunNotificationSessions: [String: ScheduledTaskNotification] = [:]

    // MARK: - Memory

    var memoryEnabled: Bool = true {
        didSet { workspaceDefaults.set(memoryEnabled, for: "memoryEnabled") }
    }

    var memoryAutoCreateEnabled: Bool = true {
        didSet { workspaceDefaults.set(memoryAutoCreateEnabled, for: "memoryAutoCreateEnabled") }
    }

    var memoryInjectEnabled: Bool = true {
        didSet { workspaceDefaults.set(memoryInjectEnabled, for: "memoryInjectEnabled") }
    }

    var memoryRetrievalMode: MemoryRetrievalMode = .balanced {
        didSet { workspaceDefaults.set(memoryRetrievalMode.rawValue, for: "memoryRetrievalMode") }
    }

    var memoryInjectionScoreThreshold: Float {
        memoryRetrievalMode.scoreThreshold
    }

    var memoryMaxContextItems: Int = 5 {
        didSet {
            let clamped = max(1, min(12, memoryMaxContextItems))
            if clamped != memoryMaxContextItems {
                memoryMaxContextItems = clamped
                return
            }
            workspaceDefaults.set(memoryMaxContextItems, for: "memoryMaxContextItems")
        }
    }

    var memoryRevision = 0
    var memoryMCPServerRunning = false
    var memoryMCPServerError: String?

    // MARK: - Notifications

    /// Whether "response complete" notifications are on. Mirrors
    /// `notificationRouting[.responseComplete]` being non-empty, also gates the
    /// pet companion's proactive alerts, and is synced to mobile as
    /// "Response notifications".
    var notificationsEnabled: Bool = true {
        didSet {
            workspaceDefaults.set(notificationsEnabled, for: "notificationsEnabled")
            if notificationsEnabled != notificationRouting.isEnabled(.responseComplete) {
                notificationRouting[.responseComplete] = notificationsEnabled ? .all : []
            }
        }
    }

    /// Which platforms (this Mac, paired devices) each notification goes to.
    var notificationRouting = NotificationRouting() {
        didSet {
            workspaceDefaults.set(notificationRouting.storageValue, for: NotificationRouting.defaultsKey)
            NotificationService.shared.routing = notificationRouting
            let responseEnabled = notificationRouting.isEnabled(.responseComplete)
            if notificationsEnabled != responseEnabled { notificationsEnabled = responseEnabled }
        }
    }

    // MARK: - GitHub Actions CI

    /// When enabled, a failing CI run on a project's current branch silently
    /// spawns a fix thread (via `sendCrossProject`) so an agent starts repairing
    /// it on the user's behalf. The failure notification fires regardless of this
    /// toggle — only the auto-fix behavior is gated. Off by default (spends tokens
    /// unprompted).
    var enableAutoCIFix: Bool = false {
        didSet { workspaceDefaults.set(enableAutoCIFix, for: "enableAutoCIFix") }
    }

    /// Per-project working-tree dirty flag (`git status` non-empty), refreshed by
    /// `refreshProjectGitDirty()`. Gates the project-level "Commit All Changes"
    /// action on project rows and briefing cards — the action is hidden only when
    /// a project is positively known to be clean (`false`). A missing entry means
    /// "not yet computed" and keeps the action visible. Held in memory only.
    var projectGitDirty: [UUID: Bool] = [:]

    /// Latest CI status per project (current branch), refreshed by the poller in
    /// `AppState+CIStatus.swift`. Held in memory only.
    var ciStatusByProject: [UUID: ProjectCIStatus] = [:]

    /// Branch and thread badges restored with the sidebar and refreshed by the CI poller.
    var branchStatus = BranchStatusSnapshot(accountID: nil)

    /// Recorded branches by session ID, so thread rows can find their PR without
    /// querying Git or SwiftData during rendering.
    var ciBranchesBySessionId: [String: [String]] = [:]
    @ObservationIgnored var checkoutBranchLookup: @Sendable (String) async -> String? = { await GitHelper.currentBranch(at: $0) }

    @ObservationIgnored let threadPullRequestMatcher = ThreadPullRequestMatcher()
    @ObservationIgnored var ciStatusRequestID: UUID?

    /// Bumped after every CI refresh so views observing CI status recompute,
    /// mirroring the `branchBriefingRevision` pattern.
    var ciStatusRevision: Int = 0

    /// The CI poller loop. Cancelled on teardown / restarted on sign-in.
    @ObservationIgnored var ciStatusPollerTask: Task<Void, Never>?

    /// Latest secrets-management status keyed by lowercased `owner/repo`,
    /// refreshed in `AppState+Secrets.swift`. Gates the per-project "Download
    /// Secret" affordance so it only shows where secrets exist. Memory only.
    var secretsStatusByRepo: [String: SecretsRepoStatus] = [:]

    /// Latest CI auto-update status keyed by lowercased `owner/repo`, refreshed
    /// in `AppState+CIUpdates.swift`. Gates the "set up CI auto-update" banner so
    /// it only shows for repos that aren't watched yet. Memory only.
    var ciStatusByRepo: [String: CIWatchStatus] = [:]

    /// Latest docs status keyed by lowercased `owner/repo`, refreshed in
    /// `AppState+Docs.swift`. Lets the docs hook decide whether to surface the
    /// "set up docs" banner without a per-chat round trip. Memory only.
    var docsStatusByRepo: [String: DocsRepoStatus] = [:]

    /// Latest release status keyed by lowercased `owner/repo`, refreshed in
    /// `AppState+Release.swift`. Drives the "set up release" banner and the
    /// "Create Release" affordances + briefing version chip. Memory only.
    var releaseStatusByRepo: [String: ReleaseRepoStatus] = [:]

    /// Per-project signature of the last CI failure we already notified / auto-fixed,
    /// so a steady-state red branch doesn't re-fire every 30s. Keyed by project id;
    /// persisted to UserDefaults so a fix isn't re-triggered across relaunches.
    @ObservationIgnored var lastHandledCIFailureSignature: [UUID: String] = [:]
    @ObservationIgnored var ciFailureEventLedgers: [UUID: CIFailureEventLedger] = [:]

    // MARK: - Focus Mode

    var focusMode: Bool = false {
        didSet { workspaceDefaults.set(focusMode, for: "focusMode") }
    }

    // MARK: - Inspector Sidebar

    var showRightSidebar: Bool = false {
        didSet { workspaceDefaults.set(showRightSidebar, for: AppStorageKeys.showRightSidebar) }
    }

    var rightInspectorWidth: Double = RightInspectorPanelLayout.defaultWidth {
        didSet { workspaceDefaults.set(rightInspectorWidth, for: AppStorageKeys.rightInspectorWidth) }
    }

    // MARK: - Task Board

    static let defaultTaskCardRetentionDays = 3

    /// Older task cards stay on the board and can be revealed in each column.
    var taskCardRetentionDays: Int = AppState.defaultTaskCardRetentionDays {
        didSet {
            let clamped = max(1, min(365, taskCardRetentionDays))
            if clamped != taskCardRetentionDays {
                taskCardRetentionDays = clamped
                return
            }
            workspaceDefaults.set(taskCardRetentionDays, for: "taskCardRetentionDays")
        }
    }

    // MARK: - Archive

    /// Auto-archive chats whose `updatedAt` is older than this many days. Pinned
    /// chats are skipped. A value <= 0 with `autoArchiveEnabled` still leaves
    /// chats alone — the toggle is authoritative.
    static let defaultArchiveRetentionDays = 7

    var autoArchiveEnabled: Bool = true {
        didSet { workspaceDefaults.set(autoArchiveEnabled, for: "autoArchiveEnabled") }
    }

    var archiveRetentionDays: Int = AppState.defaultArchiveRetentionDays {
        didSet {
            let clamped = max(1, min(365, archiveRetentionDays))
            if clamped != archiveRetentionDays {
                archiveRetentionDays = clamped
                return
            }
            workspaceDefaults.set(archiveRetentionDays, for: "archiveRetentionDays")
        }
    }

    /// Auto-delete archived chats whose `archivedAt` is older than this many days.
    /// Pinned chats are never auto-deleted. Disabled by default — destructive.
    static let defaultDeleteRetentionDays = 30

    var autoDeleteEnabled: Bool = false {
        didSet { workspaceDefaults.set(autoDeleteEnabled, for: "autoDeleteEnabled") }
    }

    var deleteRetentionDays: Int = AppState.defaultDeleteRetentionDays {
        didSet {
            let clamped = max(1, min(365, deleteRetentionDays))
            if clamped != deleteRetentionDays {
                deleteRetentionDays = clamped
                return
            }
            workspaceDefaults.set(deleteRetentionDays, for: "deleteRetentionDays")
        }
    }

    // MARK: - Attachment Auto-Preview Settings

    static let autoPreviewSettingsKey = "attachmentAutoPreviewSettings"

    var autoPreviewSettings: AttachmentAutoPreviewSettings = {
        guard let data = WorkspaceDefaults(workspaceID: AppWorkspace.personalID).data(for: AppState.autoPreviewSettingsKey),
              let settings = try? JSONDecoder().decode(AttachmentAutoPreviewSettings.self, from: data)
        else { return AttachmentAutoPreviewSettings() }
        return settings
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(autoPreviewSettings) {
                workspaceDefaults.set(data, for: AppState.autoPreviewSettingsKey)
            }
        }
    }

    /// Pending session to navigate to when a project window opens or is already open.
    /// Keyed by projectId; consumed once applied.
    var pendingNotificationSession: [UUID: String] = [:]

    /// Ref-counted set of projectIds with at least one open dedicated project window.
    /// Used to decide whether a notification tap should route to the main window or
    /// hand off to an existing project window via `pendingNotificationSession`.
    @ObservationIgnored
    var openProjectWindowCounts: [UUID: Int] = [:]

    // MARK: - Menu Bar Status

    @ObservationIgnored var usageLimitResumeTasks: [String: Task<Void, Never>] = [:]
    var latestRateLimitUsage: RateLimitUsage? { cachedRateLimitUsage(for: .claudeCode) }
    var latestCodexRateLimitUsage: RateLimitUsage? { cachedRateLimitUsage(for: .codex) }
    @ObservationIgnored var rateLimitUsageRefreshTasks: [AgentProvider: Task<RateLimitUsage?, Never>] = [:]
    @ObservationIgnored var rateLimitSamplingTask: Task<Void, Never>?
    /// Agent streams currently measuring their usage-limit cost, per provider.
    @ObservationIgnored var activeRateLimitRuns: [AgentProvider: Int] = [:]
    /// Per-provider task costs and per-model estimates over the last week,
    /// computed in the background. Drives rate-limit advice in the status line.
    var rateLimitProviderStats: [AgentProvider: RateLimitTaskCostSummary] = [:]
    @ObservationIgnored var rateLimitProviderStatsTask: Task<Void, Never>?

    // MARK: - Permissions

    var permissionMode: PermissionMode = .auto {
        didSet { workspaceDefaults.set(permissionMode.rawValue, for: "selectedPermissionMode") }
    }

    // MARK: - rxauth + autopilot

    /// Single source of truth for sign-in status. Reads through to the
    /// shared `OAuthManager`, so every UI surface (toolbar sheet, settings
    /// tab, sidebar) stays in sync regardless of which one triggered the
    /// state change. `OAuthManager` is `@Observable`, so SwiftUI tracks
    /// these reads transitively.
    var isSignedIn: Bool { rxAuth.manager.authState == .authenticated }
    var rxUser: User? { rxAuth.manager.currentUser }
    var repos: [AutopilotRepo] = []
    var isLoadingRepos = false
    /// True while a `loadMoreRepos()` call is in flight. Separate from
    /// `isLoadingRepos` so the list keeps rendering existing rows while a
    /// follow-on page is fetched and only the footer shows a spinner.
    var isLoadingMoreRepos = false
    /// Cursor returned by the server for the next page, or `nil` when the
    /// last page has been consumed.
    var repoNextCursor: String?
    /// `true` while the server reports more pages are available for the
    /// current `(search, refresh)` request.
    var repoHasMoreRepos = false
    /// Search term used for the currently loaded page set. Tracked so
    /// out-of-order responses from a stale query can be ignored.
    var repoCurrentSearch: String = ""

    /// `nil` = unknown (not yet probed), `true`/`false` = result of the last
    /// `autopilot.precheckInstallations()` call. Drives the
    /// "Install GitHub App" empty state in `AutopilotRepoSheet`.
    var hasGitHubAppInstalled: Bool?
    var isCheckingInstall = false
    var isOpeningInstallUrl = false

    /// GitHub App installations owned by the signed-in user. Used to look up
    /// owner avatars in the import-repo sheet so each row gets a recognizable
    /// glyph instead of a generic icon.
    var installations: [AutopilotInstallation] = []

    // MARK: - CLI Version

    var claudeVersion: String?
    var codexVersion: String?
    var claudeBinaryPath: String?
    var codexBinaryPath: String?

    // MARK: - Marketplace

    var marketplaceCatalog: [MarketplacePlugin] = []
    var marketplaceLoading = false
    var marketplaceInstalledNames: Set<String> = []
    var marketplacePluginStates: [String: PluginInstallStatus] = [:]
    var marketplaceCustomSources: [MarketplaceCustomSource] = []
    var marketplaceSourceError: String?

    // MARK: - Onboarding

    var claudeInstalled = false
    var codexInstalled = false
    var claudeSignedIn = false
    var codexSignedIn = false
    var onboardingCompleted = false

    // MARK: - What's New

    static let seenWhatsNewKey = "seenWhatsNewSlugs"

    /// Whether onboarding had already been completed when this launch started.
    /// Distinguishes an existing user (who should see "What's New" for newly
    /// added features) from a brand-new install (for whom nothing is "new").
    var wasOnboardedAtLaunch = false

    /// Slugs of "What's New" feature cards the user has already seen.
    var seenWhatsNewSlugs: Set<String> = []

    /// Controls presentation of the What's New sheet.
    var showWhatsNewSheet = false

    /// The batch of features being presented. Captured once when the sheet is
    /// triggered so it stays stable while cards are marked seen mid-flow (which
    /// would otherwise shrink `unseenWhatsNewFeatures` underneath the sheet).
    var whatsNewBatch: [WhatsNewFeature] = []

    // MARK: - App Initialization

    /// True once `initialize()` has finished its first run. UI shows a loading
    /// screen until this flips so we never render the main view against
    /// half-loaded projects/sessions.
    var isInitialized = false
    @ObservationIgnored var workspaceInitializationTask: Task<Void, Never>?

    // MARK: - Hook-driven UI

    /// Non-nil while a hook is showing the loading dialog; the value is the
    /// status line the hook is currently displaying.
    var hookProgressStatus: LocalizedStringKey?
    /// Non-nil while a hook is awaiting the user's pick from a choice sheet.
    var hookChoiceRequest: HookChoiceRequest?
    /// PR creation sheets keyed by the window that requested them.
    var projectPullRequestRequests: [UUID: ProjectPullRequestRequest] = [:]
    /// Non-nil while a hook is awaiting a confirm/cancel decision.
    var hookConfirmRequest: HookConfirmRequest?
    /// Non-nil to surface a failed menu/hook command as an alert (e.g. a desktop
    /// context-menu command like Create Pull Request that threw). Rendered by
    /// `HookUIModifier`, so every desktop context-menu surface is covered.
    var hookErrorMessage: String?
    /// Hook-supplied banners, keyed by surface. Each surface renders its items
    /// at their requested position (see `HookBannerHost`).
    var hookBanners: [HookBannerSurface: [HookBannerItem]] = [:]
    /// Non-nil while the secret-setup form should be presented (e.g. opened from
    /// the autopilot `.env` banner's deep link).
    var secretsSetupRequest: SecretsSetupRequest?
    /// Non-nil while the per-project secret download sheet should be presented.
    var secretsDownloadRequest: Project?
    /// Non-nil while the CI auto-update manage sheet should be presented, pinned
    /// to a repo (opened from the CI setup banner's deep link). `MainView`
    /// consumes it to present the sheet pre-targeted at that repo.
    var ciSetupRequest: CISetupRequest?
    /// Non-nil while a docs-setup new chat should be started (opened from the
    /// docs banner's deep link). `MainView` consumes it to start a fresh chat
    /// seeded with the docs-publishing skill.
    var localModelSheetRequest: LocalModelSheetRequest?

    var docsSetupRequest: DocsSetupRequest?
    /// Set when a hook/context-menu action wants to open the global docs-capable
    /// search overlay in the current window.
    var docsSearchRequest: UUID?
    /// Non-nil while the bundled User Guide should be presented, optionally at a
    /// specific section. Set from the Help menu; `MainView` consumes it to show
    /// `UserManualView`.
    var userGuideRequest: UserGuideRequest?
    /// One-shot: when a docs-setup chat is kicked off, this holds the project so
    /// `DocsHook.onSessionStart` injects the docs skill into exactly that chat's
    /// system prompt, then clears it.
    @ObservationIgnored var pendingDocsSetupProjectId: UUID?
    /// Non-nil while a release-setup new chat should be started (opened from the
    /// release banner's deep link). `MainView` consumes it to start a fresh chat
    /// seeded with the release skill.
    var releaseSetupRequest: ReleaseSetupRequest?
    /// Non-nil while the create-release sheet should be presented.
    var releaseCreateRequest: Project?
    /// One-shot: when a release-setup chat is kicked off, this holds the project
    /// so `ReleaseHook.onSessionStart` injects the release skill into exactly
    /// that chat's system prompt, then clears it.
    @ObservationIgnored var pendingReleaseSetupProjectId: UUID?
    /// Session keys of in-flight setup chats, keyed by setup kind ("release",
    /// "docs"). Recorded when a setup hook injects its skill on session start and
    /// cleared once the backing status confirms setup, so the hook can re-check on
    /// each completed turn and drop the banner once setup completes — surviving
    /// multi-turn setups (where the agent asks a question before doing the work).
    @ObservationIgnored var setupSessionKeys: [String: Set<String>] = [:]

    // MARK: - Services

    @ObservationIgnored var memoryDatabaseRouterInstance: MemoryDatabaseRouter?
    var rxAuth: RxAuthService
    let flowcyCloudBackend: FlowcyCloudBackend
    var autopilot: AutopilotService
    var secrets: SecretsService
    var ciUpdates: CIUpdateService
    /// Talks to github-pm's docs API (search, repos, documents, upload tokens).
    var docs: DocsService
    /// Talks to github-pm's release API (repos, workflows, dispatch, secret).
    var release: ReleaseService
    /// Talks to Autopilot's project board API for cloud projects.
    var projectCloud: ProjectCloudService
    /// Talks to Autopilot's notification API (send, attachments, trusted emails).
    var autopilotNotifications: AutopilotNotificationService
    /// Passkey-derived KEK cache for the secrets feature (macOS only).
    let secretsKeyVault = SecretsKeyVault()
    /// Cached enrollment status for the secrets feature: `nil` = unknown.
    var secretsEnrolled: Bool?
    let permission = PermissionServer()
    var metaStore: SessionMetaStore { core.metaStore }
    var cliStore: CLISessionStore { core.cliStore }
    var claude: ClaudeService { core.claude }
    let codex: CodexAppServer
    let acp: ACPService

    /// Test-only seam — populated by XCTests to substitute a mock backend for
    /// the production `claude` / `codex` / `acp` services. `backend(for:)`
    /// returns the override if one is registered, otherwise falls through to
    /// the real service. Production code never writes to this dictionary.
    var agentBackendOverrides: [AgentProvider: any AgentBackend] = [:]
    @ObservationIgnored var activeTurnBackends: [UUID: any AgentBackend] = [:]

    #if DEBUG
    var reminderRecordingTake: ReminderRecordingTake?
    #endif

    /// What each provider's backend reported for `availableReasoningLevels()`.
    /// A property of the agent binary rather than of any thread, so it is
    /// fetched once per provider and read by the composer's effort picker.
    var codexLevelsByModel: [String: [ReasoningLevel]] = [:]
    var acpThinkingLevelsByClient: [String: [String: [ReasoningLevel]]] = [:]
    @ObservationIgnored var acpThinkingProbes: [String: Task<[ReasoningLevel]?, Never>] = [:]
    var reasoningLevelsByProvider: [AgentProvider: [ReasoningLevel]] = [:]
    let acpRegistryService = ACPRegistryService()
    let openAISummarization = OpenAISummarizationService()
    let foundationModelSummarization = FoundationModelSummarizationService()
    var persistence: any AppStatePersistenceService
    var marketplace: MarketplaceService
    var marketplaceStateRevision = 0
    var mcp: MCPService
    var threadStore: ThreadStore
    /// Background reader over the same store as `threadStore`, for whole-table
    /// reads (launch indexes) that would otherwise run on the main thread. It
    /// is a `Sendable` value that opens its context inside each read's detached
    /// task, so constructing it here on the main actor costs nothing and binds
    /// nothing to this executor.
    let threadStoreReader: ThreadStoreReader
    /// File-backed store for document briefings, scoped to this workspace.
    let briefingStore: BriefingStore
    /// Briefing notification settings and the local history of notifications
    /// sent through Autopilot, scoped to this workspace.
    let notificationStore: NotificationStore
    var searchService = ThreadSearchService()
    var memoryService = MemoryService(globalMemories: .userGlobal)
    /// Live progress for a user-triggered full reindex. `nil` when idle.
    var reindexProgress: (done: Int, total: Int)? = nil
    let runService = RunService()
    let localWebProxy = LocalWebProxyServer()
    let ideMCPServer = IDEMCPServer()
    /// Effective checkout for each active project turn that can develop extensions.
    var extensionEnablementRequests: [ExtensionEnablementRequest] = []
    @ObservationIgnored var extensionDevelopmentWorkspaces: [UUID: URL] = [:]
    var mobileSyncObservers: [NSObjectProtocol] = []
    @ObservationIgnored var agentRelayDeliveries: [AgentRelayDestination: AgentRelayDelivery] = [:]
    @ObservationIgnored var agentRelayAuthObservationID: UUID?
    @ObservationIgnored var agentRelayAnnouncedDestinations: [String: Set<AgentRelayDestination>] = [:]
    @ObservationIgnored var agentRelayRevision = UInt64(Date().timeIntervalSince1970 * 1_000_000)

    /// The seam hooks act through (thread/IDE capabilities). Implicitly-unwrapped
    /// because it captures `self`; assigned at the end of `init`.
    var hookController: AppStateHookController!
    /// Registry + dispatcher for lifecycle hooks. See `registerBuiltInHooks()`.
    var hookManager: HookManager!
    /// Debounces and cancels automatic code reviews (countdown card + Stop /
    /// Start-now / stop-on-new-message). Driven by `CodeReviewHook`.
    var reviewScheduler: ReviewScheduler!

    /// Weak refs to every `WindowState` that's been wired up via `setupChatBridge`.
    /// Used by AppState-driven queue maintenance (e.g. `flushNextQueuedMessageIfNeeded`)
    /// to scrub stale entries out of each window's in-memory queue mirror.
    struct WeakWindowRef { weak var window: WindowState? }
    var liveWindowRefs: [WeakWindowRef] = []
    @ObservationIgnored var designSessions: [ObjectIdentifier: WorkspaceDesignSession] = [:]

    var mobileSnapshotBroadcastTask: Task<Void, Never>?
    /// Pending debounced `taskBoardUpdate` pushes, one per project.
    var mobileTaskBoardBroadcastTasks: [UUID: Task<Void, Never>] = [:]
    var lastBroadcastRunTaskSnapshots: [UUID: MobileRunTaskSnapshot] = [:]

    /// Worktrees freshly created by a mobile "create branch" request, keyed by
    /// project. Consumed by the next mobile new-session request for the same
    /// project so the thread spawns into the new worktree.
    struct MobilePendingWorktree {
        let path: String
        let branch: String
    }
    var mobilePendingWorktrees: [UUID: MobilePendingWorktree] = [:]

    // MARK: - Task Board

    @ObservationIgnored var taskSessionIndexes: [UUID: ProjectTaskSessionIndex] = [:]

    /// One `TaskBoard` per project, loaded lazily. Keyed by `Project.id`, and a
    /// non-nil entry means "already read from disk" — same convention as
    /// `runProfilesByProject` below. The global board rendered by
    /// `TaskBoardView` is an aggregation of these.
    var taskBoards: [UUID: TaskBoard] = [:] {
        didSet {
            taskSessionIndexes.removeAll(keepingCapacity: true)
            scheduleDesktopWidgetUpdate()
        }
    }
    var desktopWidgetNavigationURL: URL?
    var desktopThreadNotification: ThreadNotificationLink?
    @ObservationIgnored var desktopWidgetUpdateTask: Task<Void, Never>?
    @ObservationIgnored var desktopWidgetsActive = false
    var desktopClaudeUsageDate: Date? { core.accountRateLimits[.claudeCode]?.measuredAt }
    var desktopCodexUsageDate: Date? { core.accountRateLimits[.codex]?.measuredAt }
    /// Quick-added tasks whose properties the default agent is still filling
    /// in, so their rows can show progress.
    var classifyingTaskIds: Set<UUID> = []
    /// Task checks currently running in a linked verification chat.
    var verifyingTaskIds: Set<UUID> = []
    /// Tasks between run admission and their thread going live. They hold a
    /// run slot in their chat column so a burst of drops can't overshoot the
    /// column's concurrency limit before any stream reports as running.
    var dispatchingTaskIds: Set<UUID> = []
    /// Set once startup has loaded projects and threads; queued tasks are not
    /// started before then.
    var isTaskQueueDispatchEnabled = false

    // MARK: - Cloud Projects

    /// Every Autopilot project on the signed-in account, including ones not
    /// yet opened on this Mac. See `AppState+ProjectCloud.swift`.
    var cloudProjects: [CloudProject] = []
    /// Whether `cloudProjects` has been fetched since sign-in.
    var hasLoadedCloudProjects = false
    /// Laptops registered on the signed-in account, so a card claimed by
    /// another device can name it. See `AppState+TaskRunClaims.swift`.
    var cloudDevices: [CloudDevice] = []
    /// Cloud tasks whose run claim is being negotiated with Autopilot.
    var claimingTaskIds: Set<UUID> = []
    /// Local project cards hidden from the Tasks overview, persisted per workspace.
    var hiddenTaskProjectIds: Set<UUID> = [] {
        didSet { workspaceDefaults.set(hiddenTaskProjectIds.map(\.uuidString).sorted(), for: "hiddenTaskProjectIds") }
    }
    /// Unopened cloud project cards hidden from the Tasks overview, persisted per workspace.
    var hiddenCloudProjectIds: Set<String> = [] {
        didSet { workspaceDefaults.set(hiddenCloudProjectIds.sorted(), for: "hiddenCloudProjectIds") }
    }
    /// Local projects whose board is exchanging changes with Autopilot.
    var cloudSyncingProjectIds: Set<UUID> = []
    /// Live sync step for each active cloud project.
    var cloudSyncPhaseByProjectId: [UUID: CloudProjectSyncPhase] = [:]
    @ObservationIgnored var cloudSyncTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var cloudSyncDebounceTasks: [UUID: Task<Void, Never>] = [:]
    /// Projects changed again while their sync was running, so it re-runs.
    @ObservationIgnored var cloudSyncRerunProjectIds: Set<UUID> = []
    @ObservationIgnored var cloudNextPoll: [UUID: Date] = [:]
    @ObservationIgnored var cloudSyncPollTask: Task<Void, Never>?

    // MARK: - Run Profiles

    /// Loaded lazily per project. Keyed by `Project.id`.
    var runProfilesByProject: [UUID: [RunProfile]] = [:]

    /// Lifecycle hooks loaded lazily per project. Keyed by `Project.id`.
    var hookProfilesByProject: [UUID: [HookProfile]] = [:]

    /// Streams whose session-stop hooks have already fired, so the `.result`
    /// path and the cancel path don't double-run them for the same stream.
    var stopHooksHandledStreamIds: Set<UUID> = []

    /// Per-session count of consecutive auto-continues triggered by a failing
    /// `beforeSessionStop` hook. Bounds the fix→fail→fix loop; reset when the
    /// hook passes or the user sends a real message. Keyed by session id.
    var stopHookRepromptCounts: [String: Int] = [:]

    /// Latest code-review verdict per session, set by `CodeReviewHook` and read
    /// by `CommitPushHook` during the after-stop dispatch so a commit only
    /// happens once review passed. Keyed by session id.
    var reviewPassedBySession: [String: Bool] = [:]

    /// Number of failed-review re-prompt rounds per session, bounding the
    /// review→fix→review loop (see `CodeReviewHook`). Keyed by session id.
    var reviewRoundBySession: [String: Int] = [:]

    /// The most recent failing review's feedback per session. Carried into the
    /// next review turn (after an auto-fix) so the reviewer can focus on whether
    /// the previously-flagged issues were addressed instead of reviewing from
    /// scratch — making the re-review faster. Cleared when review passes or the
    /// user sends a real message. Keyed by session id.
    var lastReviewFeedbackBySession: [String: String] = [:]

    /// Disk-persisted draft queues loaded at init. Hydrated into each
    /// `WindowState.draftQueues` when the window is initialized so messages
    /// queued during a prior run reappear in their session's input bar.
    var persistedQueues: [String: [QueuedMessage]] = [:]

    // MARK: - MCP State

    var managedMCPBindings: [String: ManagedMCPBinding] = [:]
    var mcpServers: [MCPServerInfo] = []
    /// Keyed by `MCPServerInfo.id` (scope:projectPath:name) so rows with the same
    /// name across different scopes/projects don't collide.
    var mcpProbeResults: [String: MCPProbeResult] = [:]
    var mcpInFlightProbes: Set<String> = []
    var mcpIsLoading: Bool = false
    var mcpListError: String?
    var mcpPeriodicProbeTask: Task<Void, Never>?
    var mcpStateRevision = 0
    /// 5 minutes — balances disconnect-detection latency against probe cost
    /// (each tick spawns one stdio subprocess per stdio server).
    static let mcpPeriodicProbeInterval: UInt64 = 300 * 1_000_000_000

    /// Last project selected in any window — used to scope Local / Project MCP rows
    /// in the (window-less) Settings sheet.
    var activeProjectPath: String?

    /// Convenience init that creates a fresh, unshared `AppCore`. Used by the
    /// menu-bar / tests / any call site that doesn't yet thread a shared core.
    convenience init(
        persistence injectedPersistence: (any AppStatePersistenceService)? = nil,
        startBackgroundServices: Bool = true
    ) {
        self.init(
            core: AppCore(),
            persistence: injectedPersistence,
            startBackgroundServices: startBackgroundServices
        )
    }

    init(
        core: AppCore,
        workspace: AppWorkspace? = nil,
        persistence injectedPersistence: (any AppStatePersistenceService)? = nil,
        startBackgroundServices: Bool = true
    ) {
        self.core = core
        let workspaceSnapshot = core.workspaceRegistry.load()
        // Bind this AppState to a specific workspace when one is supplied
        // (multi-window); otherwise fall back to the registry's active workspace.
        let active = workspace ?? workspaceSnapshot.active
        self.activeWorkspace = active
        self.workspaces = workspaceSnapshot.all
        self.workspaceDefaults = WorkspaceDefaults(workspaceID: active.id)

        let metaStore = core.metaStore
        let cliStore = core.cliStore
        let claude = core.claude
        self.codex = CodexAppServer()
        self.acp = ACPService()
        self.marketplace = MarketplaceService(baseURL: active.storageURL)
        self.mcp = MCPService(baseURL: active.storageURL, claudeService: claude)
        let threadStore = ThreadStore.make(baseURL: active.storageURL)
        if active.isPersonal && !AppSupport.isTestProcess { MemoryService.registerPersonalStore(threadStore) }
        self.threadStore = threadStore
        self.threadStoreReader = ThreadStoreReader(container: threadStore.container)
        self.persistence = injectedPersistence ?? PersistenceService(metaStore: metaStore, cliStore: cliStore,
            baseURL: active.storageURL, threadReader: threadStoreReader)
        self.briefingStore = BriefingStore(
            baseURL: active.storageURL.appendingPathComponent("briefings", isDirectory: true)
        )
        let rxAuth = RxAuthService(keychainService: active.rxAuthKeychainService)
        self.rxAuth = rxAuth
        self.flowcyCloudBackend = FlowcyCloudBackend(auth: rxAuth, permission: permission)
        self.autopilot = AutopilotService(rxAuth: rxAuth)
        self.secrets = SecretsService(rxAuth: rxAuth)
        self.ciUpdates = CIUpdateService(rxAuth: rxAuth)
        self.docs = DocsService(rxAuth: rxAuth)
        self.release = ReleaseService(rxAuth: rxAuth)
        self.projectCloud = ProjectCloudService(rxAuth: rxAuth)
        self.autopilotNotifications = AutopilotNotificationService(rxAuth: rxAuth)
        self.notificationStore = NotificationStore(
            baseURL: active.storageURL.appendingPathComponent("notifications", isDirectory: true)
        )
        loadWorkspaceSettings()
        threadStore.onCodingPlansChanged = { [weak self] in self?.scheduleBriefingPlansRefresh() }
        configureRuntimeServices(startBackgroundServices: startBackgroundServices)

        if startBackgroundServices {
            permissionRequestTask = Task { [weak self, permission] in
                for await change in await permission.subscribeToChanges() {
                    guard let self else { break }
                    switch change {
                    case .queued(let request): queuePermissionRequest(request)
                    case .withdrawn(let request): clearResolvedPermissionRequests([request])
                    }
                }
            }
        }
    }

    deinit {
        permissionRequestTask?.cancel()
    }

    // MARK: - Relocated Stored Properties

    /// snapshot and every subsequent `load_more_messages` page reuse one parse
    /// instead of re-reading the whole jsonl each time — without holding many
    /// threads in memory. Live (streaming) sessions bypass this entirely.
    var mobileFullMessageCache: (sessionID: String, messages: [ChatMessage])?


    /// Last seen jsonl byte size per session — used as a cheap drift signal
    /// in `reconcileFromDisk` so the no-drift path skips the full mmap+parse.
    var lastReconciledJsonlSize: [String: UInt64] = [:]

    /// Monotonic counter stamped into every outgoing `SnapshotPayload.seq`.
    /// Lets mobile reject snapshots that arrive out of order — a fresher one
    /// sent right after an older one is no longer at risk of being clobbered
    /// when the older one finally lands on the relay. Starts at `1` so any
    /// non-zero value distinguishes "stamped by a sequencing-aware desktop"
    /// from the wire default (`nil`).
    @ObservationIgnored
    /// Seeded from wall-clock milliseconds so snapshot sequence numbers keep
    /// increasing across app relaunches. Phones drop snapshots whose `seq` is
    /// not above the last one they applied, so restarting from 0 made every
    /// snapshot after a Mac relaunch look stale and froze the mobile mirror.
    var mobileSnapshotSeq = UInt64(Date().timeIntervalSince1970 * 1000)

    /// In-flight background file-edit detection tasks keyed by session id so
    /// turn completion (`CodeReviewHook`, `saveSession`) awaits all pending
    /// shell/structured edit captures without blocking command execution.
    @ObservationIgnored
    var pendingShellDetectionTasks: [String: [UUID: Task<Void, Never>]] = [:]

    /// In-flight `WorkspaceChangeTracker.streamDidStart` registrations, keyed by
    /// stream id. Registration runs off the stream's critical path (it can run
    /// git); `shellTrackerEndStream` awaits it so the tracker never keeps a
    /// registration for a stream that has already ended.
    @ObservationIgnored
    var shellTrackerBeginTasks: [UUID: Task<Void, Never>] = [:]

}
