import Foundation
import Combine
import CryptoKit
import RxCodeCore
import RxCodeChatKit
import RxCodeSync
import SwiftUI
import UIKit
import os.log

/// A pending request to open a thread from a link or notification.
/// The request ID lets tapping the same link trigger navigation again.
struct MobileDeepLink: Equatable {
    let sessionID: String
    let projectID: UUID?
    var opensRemoteWorkspace = false
    let requestID = UUID()
}

struct PairedDesktop: Codable, Identifiable, Equatable, Hashable {
    var pubkeyHex: String
    var voiceCalls: VoiceCallCapabilities?
    var voipRegistrationID: UUID?
    var voipRegistered: Bool?
    var displayName: String
    var pairedAt: Date
    var lastSeen: Date?
    /// The relay server URL this desktop was paired through.
    var relayURL: String?

    /// Composite id: same Mac paired via different relays produces distinct entries.
    var id: String {
        Self.compositeID(pubkeyHex: pubkeyHex, relayURL: relayURL)
    }

    /// Normalize a relay URL string for comparison (trim whitespace/slashes, lowercase).
    static func normalizeRelay(_ relayURL: String?) -> String {
        (relayURL ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Build the composite id (pubkey + normalized relay) without an instance,
    /// so inbound handlers can locate the entry for a specific relay.
    static func compositeID(pubkeyHex: String, relayURL: String?) -> String {
        "\(pubkeyHex)::\(normalizeRelay(relayURL))"
    }

    /// Selects the pairing an inbound unpair targets. The unpair arrives over the
    /// relay this client is currently connected to, so it identifies the entry for
    /// that specific relay — matching by pubkey alone would remove an entry for the
    /// same Mac on a *different* relay. Falls back to the sole pairing for a Mac
    /// when there is only one (covers legacy entries that predate stored relay
    /// URLs), and returns `nil` when the choice is ambiguous so we never remove the
    /// wrong relay's entry.
    static func matchForUnpair(in desktops: [PairedDesktop], fromHex: String, currentRelay: String?) -> PairedDesktop? {
        let samePubkey = desktops.filter { $0.pubkeyHex == fromHex }
        let targetID = compositeID(pubkeyHex: fromHex, relayURL: currentRelay)
        return samePubkey.first(where: { $0.id == targetID }) ?? (samePubkey.count == 1 ? samePubkey.first : nil)
    }

    /// Human-readable relay host for display (e.g. "relay.example.com").
    var relayDisplayName: String? {
        guard let urlString = relayURL,
              let url = URL(string: urlString),
              let host = url.host else { return nil }
        return host
    }
}

/// Single source of truth for the mobile app. Owns the `SyncClient`, the
/// decoded projects/sessions/messages mirrored from the paired desktop, and
/// the pairing flow.
@MainActor
final class MobileAppState: ObservableObject {
    enum PairingStatus: Equatable {
        case idle
        case inProgress
        case failed(String)
    }

    @Published var isPaired: Bool = false
    @Published var pairedDesktopName: String = ""
    @Published var pairedDesktopPubkey: String = ""
    @Published var pairedDesktops: [PairedDesktop] = []
    @Published var connectionState: RelayClient.ConnectionState = .disconnected
    /// Active transport path per paired desktop (pubkey-hex → path). Runtime-only,
    /// drives the "Direct · LAN" / "Relay" badge. Absent ⇒ relay.
    @Published var activePathByDesktop: [String: ConnectionPathKind] = [:]
    /// Measured direct-path handshake RTT (ms) per paired desktop. Runtime-only.
    @Published var directRTTByDesktop: [String: Int?] = [:]
    @Published var relayURL: URL
    private let pairingTone = MobileAgentConnectionTone()
    private var backgroundedDuringPairing = false
    @Published var pairingStatus: PairingStatus = .idle {
        didSet {
            guard pairingStatus != oldValue else { return }
            if pairingStatus == .inProgress, pairedDesktops.isEmpty {
                pairingTone.startPairing()
            } else {
                pairingTone.stop()
                if backgroundedDuringPairing {
                    backgroundedDuringPairing = false
                    handleScenePhase(.background)
                }
            }
        }
    }

    @Published var projects: [Project] = [] {
        didSet { cachedBriefingGroups = nil; cachedBriefingTimeline = nil }
    }
    @Published var sessions: [SessionSummary] = [] {
        didSet {
            guard sessions != oldValue else { return }
            let start = ContinuousClock.now
            sessionListIndex = MobileSessionListIndex(sessions: sessions)
            logger.debug("PERFORMANCE: mobile session index sessions=\(self.sessions.count, privacy: .public) projects=\(self.sessionListIndex.projects.count, privacy: .public) duration=\(String(describing: start.duration(to: .now)), privacy: .public)")
        }
    }
    private(set) var sessionListIndex = MobileSessionListIndex()
    @Published var branchBriefings: [MobileBranchBriefing] = [] {
        didSet { cachedBriefingGroups = nil; cachedBriefingTimeline = nil }
    }
    @Published var briefingPlans: [CodingPlanActivity] = [] {
        didSet { cachedBriefingGroups = nil; cachedBriefingTimeline = nil }
    }
    private var cachedBriefingGroups: [GroupedBriefing]?
    private var cachedBriefingTimeline: (filters: MobileBriefingFilters, calendar: Calendar, start: Date, end: Date, sections: [MobileBriefingDaySection])?

    /// Transport and chat updates publish frequently. Sort the timeline only
    /// when its inputs change or an entry crosses a date-filter boundary.
    func briefingSections(filters: MobileBriefingFilters, now: Date = .now, calendar: Calendar = .current) -> [MobileBriefingDaySection] {
        if let cached = cachedBriefingTimeline, cached.filters == filters,
           cached.calendar == calendar, now >= cached.start, now < cached.end {
            return cached.sections
        }
        let entries = filters.entries(groups: briefingGroups, documents: briefingDocuments,
                                      currentBranches: projectBranches, projects: projects, now: now, calendar: calendar)
        let sections = MobileBriefingFilters.daySections(entries, calendar: calendar)
        var end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let days: Int? = switch filters.timeRange {
        case .week: 7
        case .month: 30
        default: nil
        }
        if let days {
            for entry in entries {
                if let expiry = calendar.date(byAdding: .day, value: days, to: entry.createdAt) {
                    end = min(end, expiry)
                }
            }
        }
        cachedBriefingTimeline = (filters, calendar, now, end, sections)
        return sections
    }

    /// Shared by the grid, filter menu, iPad list and detail view. Unrelated
    /// state publications must not rebuild and sort the entire thread history.
    var briefingGroups: [GroupedBriefing] {
        if let cachedBriefingGroups { return cachedBriefingGroups }
        let groups = groupBriefings(briefings: branchBriefings, threads: threadSummaries, plans: briefingPlans)
            .sortedByProjectOrder(projects)
        cachedBriefingGroups = groups
        return groups
    }
    @Published var usageDashboard = UsageDashboard()
    @Published var briefingDocuments: [MobileBriefingDocument] = [] {
        didSet { cachedBriefingTimeline = nil }
    }
    @Published var briefingContentResult: BriefingContentResultPayload?
    @Published var isLoadingBriefingContent = false
    var pendingBriefingContentID: UUID?
    @Published var briefingAssetFileURL: URL?
    var briefingAssetPendingURL: URL?
    var briefingAssetWriteHandle: FileHandle?
    var briefingAssetBytesReceived: Int64 = 0
    @Published var threadSummaries: [MobileThreadSummary] = [] {
        didSet { cachedBriefingGroups = nil; cachedBriefingTimeline = nil }
    }
    @Published var ciStatusByProject: [UUID: ProjectCIStatus] = [:]
    @Published var agentHub = AgentHubSnapshot()
    var petReactions = PetReactions()
    @Published var petModels: [String: MobilePetModel] = [:]
    var petTransfers: [String: Task<Void, Never>] = [:]
    var agentHubSequence: UInt64?
    var receivedLiveAgentHub = false
    let agentHistoryCache: MobileAgentHistoryCache
    private(set) lazy var agentOutbox = makeAgentOutbox()
    var restoredThreadHistories: Set<String> = []
    var agentRelayHistory: [String: MobileAgentRelayHistory] = [:]
    var agentRelaySubscription: MobileAgentRelaySubscription?
    var automaticHistorySessions: Set<String> = []
    var threadHistoryAnchors: [String: UUID] = [:]
    var dirtyThreadHistories: Set<String> = []
    var threadHistorySaveTask: Task<Void, Never>?
    @Published var latestAgentResult: AgentResultPayload?
    let agentScreen = MobileAgentScreen()
    @Published var showingAgentScreen = false
    @Published var desktopSettings: MobileSettingsSnapshot?
    /// Agent rate-limit usage mirrored from the paired desktop. `nil` until the
    /// first snapshot arrives, or when paired with a desktop that predates
    /// usage sync.
    @Published var desktopUsage: MobileUsageSnapshot?
    /// Desktop CPU/memory/thermal load mirrored from the paired desktop. `nil`
    /// until the first snapshot arrives, or when paired with a desktop that
    /// predates computer-status sync.
    @Published var desktopHostMetrics: HostMetricsSnapshot?
    /// Desktop HTTP proxy used by the in-app browser to load localhost URLs
    /// from the paired Mac instead of from the iPad.
    @Published var desktopWebProxy: MobileWebProxyInfo?
    /// Current git branch per project, mirrored from the desktop's snapshot.
    @Published var projectBranches: [UUID: String] = [:] {
        didSet { cachedBriefingTimeline = nil }
    }
    /// Local branch list per project, mirrored from the desktop's snapshot.
    @Published var availableBranchesByProject: [UUID: [String]] = [:]
    /// Per-project working-tree dirty flag, mirrored from the desktop's snapshot.
    /// Gates the project-level "Commit All Changes" action — hidden when a
    /// project is positively known to be clean. A missing entry (older desktop or
    /// not-yet-synced) is treated as "unknown" and keeps the action visible.
    @Published var projectDirtyByProject: [UUID: Bool] = [:]
    /// Desktop-owned run profiles per project, mirrored into the mobile app.
    @Published var runProfilesByProject: [UUID: [RunProfile]] = [:]
    /// Recent and active run tasks mirrored from the desktop.
    @Published var runTasks: [MobileRunTaskSnapshot] = []
    @Published var inFlightRunProfileRequests: Set<UUID> = []
    @Published var lastRunProfileError: String?
    /// Auto-detected runnables (Xcode schemes, npm scripts, Make targets) per
    /// project. Produced by the desktop's `RunProfileDetector` and requested on
    /// demand when the run profile screen opens — never computed on mobile.
    @Published var detectedRunnablesByProject: [UUID: DetectedRunnables] = [:]
    /// Projects with an in-flight detection request, keyed by project id.
    @Published var runnableDetectInFlight: Set<UUID> = []
    @Published var runnableDetectError: String?
    var pendingRunnableDetectRequestID: UUID?

    // MARK: - Remote desktop config: Skills

    /// Marketplace catalog mirrored from the desktop, with per-plugin install
    /// state. Populated lazily when the skill screen opens.
    @Published var skillCatalog: [MobileSkillPlugin] = []
    @Published var skillCatalogLoading = false
    @Published var skillCatalogError: String?
    @Published var skillSources: [MobileSkillSource] = []
    /// Plugin ids with an in-flight install/uninstall request — drives per-row
    /// spinners.
    @Published var inFlightSkillMutations: Set<String> = []
    @Published var inFlightSkillSourceMutations: Set<String> = []
    @Published var lastSkillError: String?
    /// The latest catalog request id, so a stale reply is discarded.
    var pendingSkillCatalogRequestID: UUID?
    var skillSourceMutationKeys: [UUID: String] = [:]

    // MARK: - Remote desktop config: ACP agent clients

    @Published var acpRegistryAgents: [MobileACPRegistryAgent] = []
    @Published var acpInstalledClients: [MobileACPClient] = []
    @Published var acpRegistryLoading = false
    @Published var acpRegistryError: String?
    /// Registry-agent ids or installed-client ids with an in-flight mutation.
    @Published var inFlightACPMutations: Set<String> = []
    @Published var lastACPError: String?
    var pendingACPRegistryRequestID: UUID?
    /// Maps an ACP mutation request id to the identity key tracked in
    /// `inFlightACPMutations`, so the result clears the right row.
    var acpMutationKeys: [UUID: String] = [:]

    // MARK: - Remote desktop config: MCP servers

    @Published var mcpServers: [MobileMCPServer] = []
    @Published var mcpConfigLoading = false
    @Published var mcpConfigError: String?
    /// Server names with an in-flight add/remove/toggle request.
    @Published var inFlightMCPMutations: Set<String> = []
    @Published var lastMCPError: String?
    var pendingMCPConfigRequestID: UUID?

    // MARK: - Remote desktop config: Autopilot

    /// Outstanding autopilot requests keyed by `clientRequestID`. Each entry is
    /// resumed exactly once — by the matching `.autopilotResult`, by a timeout,
    /// or by `clearDesktopMirror()` on unpair/desktop-switch.
    var pendingAutopilotRequests: [UUID: CheckedContinuation<AutopilotResultPayload, Error>] = [:]
    /// Cached rxlab account status from the active desktop, shown on the
    /// Autopilot screen header. `nil` until first loaded.
    @Published var autopilotAccount: AutopilotAccountStatus?

    // MARK: - Remote desktop: Task boards

    /// Per-project task boards mirrored from the active desktop.
    @Published var desktopTaskUnavailable = false
    /// Set while the relay is stopped because the app went to the background,
    /// so that deliberate disconnect isn't mistaken for the Mac being
    /// unreachable (which would flash the connection error on resume).
    var relaySuspendedForBackground = false
    /// Set when the app goes to the background and cleared only by the first
    /// snapshot that arrives after returning to the foreground. While set, the
    /// mirrored workspace is treated as stale: the relay socket can look
    /// connected on resume while the session, subscription or direct link
    /// behind it is dead, so the UI shows the reconnecting page instead of
    /// letting the user act on outdated state.
    @Published var isResumingFromBackground = false
    @Published var usesCloudTasks = false
    @Published var cloudTaskProjects: [Project] = []
    var cloudActivityReads: [UUID: (id: UUID, account: String?, recipient: String, project: String, task: Task<Void, Error>)] = [:]
    @Published var cloudTaskActivityByProject: [UUID: [String: CloudTaskActivity]] = [:]
    @Published var cloudTaskBoards: [UUID: MobileTaskBoardSnapshot] = [:]
    // Serialize each cloud board's reads and writes so a late fetch cannot undo a view edit.
    var cloudTaskBoardCalls: [UUID: (id: UUID, fetch: Bool, account: String?, task: Task<TaskBoardResultPayload, Error>)] = [:]
    var taskCloud: MobileCloudState?
    /// Which paired Mac each task was last run on, and its session there;
    /// keyed by `taskRunLinkKey(for:)`. Persisted across launches.
    @Published var taskRunLinks: [String: MobileTaskRunLink] = MobileTaskRunLink.loadAll()

    @Published var taskBoardsByProject: [UUID: MobileTaskBoardSnapshot] = [:]
    /// The active Mac's projects from the on-device task cache, listed on the
    /// Tasks tab until its first snapshot delivers the real project list.
    @Published var cachedDesktopTaskProjects: [Project] = []
    /// Pending debounced write of the on-device task cache.
    var taskCacheSaveTask: Task<Void, Never>?
    /// Projects whose board fetch is in flight.
    @Published var loadingTaskBoardProjects: Set<UUID> = []
    /// Outstanding task-board requests keyed by `clientRequestID`; resolved by
    /// the matching `.taskBoardResult`, a timeout, or a desktop switch.
    var pendingTaskBoardRequests: [UUID: CheckedContinuation<TaskBoardResultPayload, Error>] = [:]
    /// Card moves awaiting their reply, per project. While any are in flight
    /// (and briefly after), incoming board snapshots are held back so a reply
    /// to an earlier move can't snap a later, still-pending card back.
    var taskMovesInFlight: [UUID: Int] = [:]
    /// The newest snapshot held back per project, applied once moves settle.
    var deferredTaskBoardSnapshots: [UUID: MobileTaskBoardSnapshot] = [:]
    var deferredCloudTaskBoardSnapshots: [UUID: MobileTaskBoardSnapshot] = [:]
    var taskBoardSettleTasks: [UUID: Task<Void, Never>] = [:]
    /// Derives and caches the passkey PRF KEK so secrets are decrypted/encrypted
    /// on-device — the desktop only relays opaque ciphertext.
    let secretsKeyVault = MobileSecretsKeyVault()
    /// IDs of branch operations awaiting a `BranchOpResultPayload`. Used so the
    /// UI can render a spinner on the chip while the desktop runs git.
    @Published var inFlightBranchOps: Set<UUID> = []
    /// Last branch op error message, surfaced once and cleared by the UI.
    @Published var lastBranchOpError: String?
    @Published var messagesBySession: [String: [ChatMessage]] = [:]
    /// Maps stale mobile-visible session ids, such as a temporary
    /// pending-mobile id, to the authoritative desktop session id.
    @Published var sessionIDRedirects: [String: String] = [:]
    /// Sessions the desktop currently reports as producing reasoning/thinking
    /// tokens. Drives the "Thinking…" label in the streaming indicator.
    @Published var thinkingSessions: Set<String> = []
    /// Sessions known to have messages older than the window currently held in
    /// `messagesBySession`. Drives the scroll-up "load more" affordance.
    @Published var sessionsWithMoreMessages: Set<String> = []
    /// Sessions with an in-flight `load_more_messages` request.
    @Published var loadingMoreSessions: Set<String> = []
    /// Only the selected thread is subscribed. Each attempt has its own timeout.
    @Published var pendingThreadMessageRequest: (id: UUID, sessionID: String)?
    /// Maps an outstanding load-more request ID to its session, so a late
    /// `more_messages` reply lands on the right thread.
    var pendingLoadMoreRequests: [UUID: LoadMoreMessagesRequestPayload] = [:]
    /// Messages per history page — must match the desktop's expectation.
    static let messagePageSize = 30
    @Published var activeSessionID: String?
    /// Consumed by the root navigation when it opens the linked thread.
    @Published var pendingDeepLink: MobileDeepLink?
    @Published var pendingPermission: PermissionRequestPayload?
    /// Every `AskUserQuestion` call the desktop currently has awaiting an
    /// answer, across all sessions. Mirrored from the desktop's queue; the chat
    /// view filters it by session to drive the question banner and sheet.
    @Published var pendingQuestions: [PendingQuestionPayload] = []
    /// IDE and computer-use prompts awaiting a decision, across all sessions.
    @Published var pendingConfirmations: [PendingConfirmationPayload] = []

    @Published var searchQuery: String = ""
    @Published var searchProjectIDs: [UUID] = []
    @Published var searchThreadHits: [SearchHit] = []
    /// Published-docs matches for the current query, mirrored from the desktop.
    /// Empty when the query is cleared or the desktop returned no docs.
    @Published var searchDocHits: [DocsSearchHit] = []
    @Published var isSearching: Bool = false
    /// Whether the mobile app has received its first snapshot from the desktop
    /// since launch or pairing. Used to show a loading state instead of
    /// "No Projects" when waiting for the initial sync.
    @Published var hasReceivedInitialSnapshot: Bool = false

    /// Sequence number of the most recently applied snapshot from the desktop.
    /// `nil` until the first stamped snapshot lands. Inbound snapshots whose
    /// seq is not strictly greater than this are dropped — the desktop may
    /// send a fresher snapshot before an older one finishes traversing the
    /// relay, and applying the older one would replace freshly-streamed
    /// `activeSessionMessages` with a stale page (the symptom users see as
    /// "my chat suddenly went back in time" or "the streaming text vanished").
    /// Reset to `nil` on unpair / desktop switch so the next first-snapshot
    /// from a fresh desktop is always accepted.
    var lastAppliedSnapshotSeq: UInt64?
    /// When the last `request_snapshot` went out. Requests arriving within
    /// `snapshotRequestCoalesceInterval` of it are folded into one trailing
    /// request, so connection churn can't flood the desktop (and this device)
    /// with full snapshots.
    var lastSnapshotRequestAt: Date?
    var trailingSnapshotRequestTask: Task<Void, Never>?
    static let snapshotRequestCoalesceInterval: TimeInterval = 1.0
    var pendingSearchID: UUID?
    var searchDebounceTask: Task<Void, Never>?

    /// Backing data for the thread "View Changes" sheet — thread file edits and
    /// uncommitted git changes for one thread. Nil until first loaded; carries
    /// its own `sessionID` so a stale result for another thread is ignored.
    @Published var threadChanges: ThreadChangesResultPayload?
    @Published var isLoadingThreadChanges: Bool = false
    var pendingThreadChangesID: UUID?
    @Published var remoteFileResult: RemoteFileResultPayload?
    @Published var isLoadingRemoteFile: Bool = false
    var pendingRemoteFileID: UUID?

    @Published var remoteFolderRoot: RemoteFolderNode?
    @Published var remoteFolderIsLoading = false
    @Published var remoteFolderError: String?
    @Published var remoteProjectCreateInFlight = false
    @Published var remoteProjectCreateError: String?
    @Published var lastCreatedProjectID: UUID?
    @Published var remoteProjectDeleteError: String?
    var pendingFolderTreeRequestID: UUID?
    var pendingCreateProjectRequestID: UUID?
    var pendingDeleteProjectRequestID: UUID?

    var identity: DeviceIdentity
    var client: SyncClient
    let logger = Logger(subsystem: "com.idealapp.RxCodeMobile", category: "MobileAppState")
    var eventTask: Task<Void, Never>?
    /// Serializes background/foreground relay transitions so a delayed
    /// `stop()` can never land after a later `start()` and leave the relay
    /// permanently disconnected.
    var lifecycleTask: Task<Void, Never>?
    var pairingTimeoutTask: Task<Void, Never>?
    var apnsTokenHex: String?
    var apnsEnvironment: String?
    let voicePush = MobileVoicePushRegistration()
    var clientStarted = false

    static let pairingTimeoutSeconds: UInt64 = 25
    static let pairedDesktopsKey = "mobileSync.pairedDesktops"
    static let activeDesktopPubkeyKey = "mobileSync.activeDesktopPubkey"
    static let legacyDesktopPubkeyKey = "mobileSync.desktopPubkey"
    static let legacyDesktopNameKey = "mobileSync.desktopName"
    static let mobilePubkeyKey = "mobileSync.mobilePubkey"
    static var currentAPNsEnvironment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    init(agentHistoryCache: MobileAgentHistoryCache = MobileAgentHistoryCache()) {
        // UI-test seam: rewrites the relay URL and clears stale pairing before
        // the reads below. No-op outside Debug builds / UI-test launches.
        UITestSupport.applyDefaultsOverrides()
        self.agentHistoryCache = agentHistoryCache
        let stored = UserDefaults.standard.string(forKey: "mobileSync.relayURL")
        let initial = URL(string: stored ?? Self.defaultRelayURLString)
            ?? URL(string: Self.defaultRelayURLString)!
        self.relayURL = initial
        if UITestSupport.isActive || AppSupport.isUnitTesting {
            // UI tests run an unsigned build, where the shared Keychain access
            // group is unavailable and `loadOrCreate` would trap. The mock
            // relay learns the mobile public key from each envelope, so an
            // ephemeral per-launch identity is sufficient and skips the Keychain.
            self.identity = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        } else {
            do {
                // Shared access group lets the Notification Service Extension
                // read the private key for decrypting APNs alerts. The bare
                // group suffix is matched against the (already-expanded)
                // entitlement — never pass the literal `$(AppIdentifierPrefix)…`
                // here, that's a build-time substitution, meaningless at runtime.
                self.identity = try DeviceIdentity.loadOrCreate(
                    accessGroup: Self.keychainAccessGroup
                )
            } catch {
                Logger(subsystem: "com.idealapp.RxCodeMobile", category: "MobileAppState")
                    .error("[MobileIdentity] load failed accessGroup=\(Self.keychainAccessGroup, privacy: .public): \(error.localizedDescription, privacy: .public)")
                fatalError("Failed to load mobile device identity: \(error)")
            }
        }
        self.client = SyncClient(identity: identity, relayURL: initial, directPathsEnabled: Self.directPathsEnabledSetting)
        logger.info("[MobileIdentity] loaded publicKey=\(String(self.identity.publicKeyHex.prefix(12)), privacy: .public) accessGroup=\(Self.keychainAccessGroup, privacy: .public)")
        loadPairedDesktops()
        #if DEBUG
        applyUITestPairingIfNeeded()
        #endif
    }

    /// Bare suffix as declared (post-`$(AppIdentifierPrefix)`) in
    /// `RxCodeMobile.entitlements` and the NSE entitlements file.
    static let keychainAccessGroupSuffix = "app.rxlab.rxcodemobile.shared"

    /// Fully-qualified access group resolved at runtime (e.g.
    /// `T7GYB573Y6.app.rxlab.rxcodemobile.shared`). iOS requires the prefixed
    /// form when calling `SecItem*`.
    static var keychainAccessGroup: String {
        DeviceIdentity.resolveAccessGroup(suffix: keychainAccessGroupSuffix)
    }

    /// User preference for peer-to-peer direct paths. Defaults to on.
    static var directPathsEnabledSetting: Bool {
        if UserDefaults.standard.object(forKey: "mobileSync.directPathsEnabled") == nil { return true }
        return UserDefaults.standard.bool(forKey: "mobileSync.directPathsEnabled")
    }

    /// Toggle peer-to-peer direct paths, persist the choice, and rebuild the
    /// client so it takes effect immediately.
    func setDirectPathsEnabled(_ enabled: Bool) async {
        guard enabled != Self.directPathsEnabledSetting else { return }
        UserDefaults.standard.set(enabled, forKey: "mobileSync.directPathsEnabled")
        logger.info("[MobileSync] direct paths \(enabled ? "enabled" : "disabled", privacy: .public) — rebuilding client")
        let wasStarted = clientStarted
        eventTask?.cancel()
        eventTask = nil
        let oldClient = client
        resetConnectionPaths()
        client = SyncClient(identity: identity, relayURL: relayURL, directPathsEnabled: enabled)
        await oldClient.stop()
        if wasStarted { await startClient() }
    }

    static var defaultRelayURLString: String {
        #if DEBUG
        return "ws://localhost:8787/ws"
        #else
        return "wss://relay.rxlab.app/ws"
        #endif
    }

    var localPublicKeyHex: String { identity.publicKeyHex }

    var activePairedDesktop: PairedDesktop? {
        // Match both pubkey and relay to identify the correct pairing when the
        // same Mac is paired via multiple relays.
        let currentRelay = relayURL.absoluteString.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return pairedDesktops.first { desktop in
            guard desktop.pubkeyHex == pairedDesktopPubkey else { return false }
            let desktopRelay = (desktop.relayURL ?? "").lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return desktopRelay == currentRelay
        } ?? pairedDesktops.first { $0.pubkeyHex == pairedDesktopPubkey }
    }

    func start() {
        Task { @MainActor in
            guard !clientStarted else { return }
            await startClient()
        }
    }

    func wakeForVoiceCall(from desktop: PairedDesktop, id: UUID) async {
        guard MobileCallCoordinator.shared.current?.id == id else { return }
        if let value = desktop.relayURL, let url = URL(string: value), url != relayURL {
            await updateRelayForPairingIfNeeded(url)
        } else if !clientStarted {
            await startClient()
        } else if relaySuspendedForBackground || connectionState != .connected {
            relaySuspendedForBackground = false
            enqueueLifecycle(label: "incoming voice call") { [client] in await client.start() }
            await lifecycleTask?.value
        }
        if MobileCallCoordinator.shared.current?.id == id { MobileCallCoordinator.shared.reconcile() }
    }

    /// Drive the relay connection from the app lifecycle. iOS suspends the
    /// process shortly after backgrounding, which kills the WebSocket on an
    /// unpredictable schedule; disconnecting deterministically keeps the
    /// relay's registration table in sync with reality and gives a clean,
    /// single re-register on the next foreground.
    func handleScenePhase(_ phase: ScenePhase) {
        guard clientStarted else {
            logger.info("[Lifecycle] handleScenePhase \(String(describing: phase), privacy: .public) ignored — clientStarted=false")
            return
        }
        switch phase {
        case .background:
            flushThreadHistorySaves()
            if pairingStatus == .inProgress {
                backgroundedDuringPairing = true
                return
            }
            guard MobileCallCoordinator.shared.current == nil else { return }
            logger.info("[Lifecycle] entering background — disconnecting relay")
            relaySuspendedForBackground = true
            if isPaired, !isResumingFromBackground { isResumingFromBackground = true }
            // `stop()` tears direct links down without reporting a path change.
            resetConnectionPaths()
            enqueueLifecycle(label: "background/stop") { [client] in await client.stop() }
        case .active:
            backgroundedDuringPairing = false
            guard relaySuspendedForBackground else {
                logger.debug("PERFORMANCE: foreground relay start skipped; client already active")
                return
            }
            logger.info("[Lifecycle] entering foreground — reconnecting relay")
            relaySuspendedForBackground = false
            enqueueLifecycle(label: "foreground/start") { [client] in await client.start() }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.lifecycleTask?.value
                await self.resyncAfterReconnect(reason: "foreground_resume")
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    /// Chain a relay lifecycle transition after any in-flight one so they run
    /// strictly in the order the scene phases arrived. Two bare `Task {}`s race:
    /// a background `stop()` could otherwise complete after a foreground
    /// `start()` and disable the relay for good.
    private func enqueueLifecycle(label: String, _ work: @escaping @Sendable () async -> Void) {
        let previous = lifecycleTask
        lifecycleTask = Task { [logger] in
            logger.info("[Lifecycle] \(label, privacy: .public) queued — awaiting previous transition")
            await previous?.value
            logger.info("[Lifecycle] \(label, privacy: .public) running")
            await work()
            logger.info("[Lifecycle] \(label, privacy: .public) done")
        }
    }

    /// Serialize manual recovery with background/foreground transitions.
    func reconnectToDesktop() async {
        resetConnectionPaths()
        enqueueLifecycle(label: "manual/reconnect") { [client] in
            await client.stop()
            await client.start()
        }
        await lifecycleTask?.value
        await resyncAfterReconnect(reason: "manual_reconnect")
    }

    /// Pull fresh state after the relay was rebuilt. Re-subscribes the open
    /// thread (the Mac may have restarted and lost the subscription, which
    /// would leave the chat without live updates) and requests a snapshot,
    /// which is what clears `isResumingFromBackground`.
    func resyncAfterReconnect(reason: String) async {
        guard isPaired else {
            if isResumingFromBackground { isResumingFromBackground = false }
            return
        }
        // The Mac's snapshot counter may have restarted while we were away;
        // accept whatever it sends next instead of dropping it as stale.
        lastAppliedSnapshotSeq = nil
        trailingSnapshotRequestTask?.cancel()
        trailingSnapshotRequestTask = nil
        lastSnapshotRequestAt = nil
        logger.info("[MobileSync] resync after reconnect reason=\(reason, privacy: .public) activeSession=\(self.activeSessionID ?? "<nil>", privacy: .public)")
        if let sessionID = activeSessionID, !MobileDraftSessionID.isDraft(sessionID),
           !hasActiveAgentRelayReplay {
            // `subscribe_session` also makes the Mac send a snapshot.
            await subscribe(to: sessionID)
        } else {
            await requestSnapshot(reason: reason)
        }
    }

    func startClient() async {
        clientStarted = true
        for desktop in pairedDesktops {
            try? await client.addPeer(desktop.pubkeyHex)
        }
        let events = await client.events()
        eventTask?.cancel()
        eventTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await event in events {
                self.handle(event)
            }
        }
        await client.start()
        // Re-request snapshot on every (re)start so we don't show stale state.
        if isPaired {
            await requestSnapshot(reason: "client_start")
            await reportAPNsTokenIfPending()
        }
    }
}

@MainActor
enum MobileHaptics {
    static func buttonTap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func qrScanned() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    static func connected() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func connectionError() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    /// Soft success cue when the desktop agent finishes a turn.
    static func streamFinished() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    /// Warning cue for things that block progress until the user acts:
    /// permission prompts, AskUserQuestion, and ExitPlanMode confirmation.
    static func attentionNeeded() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}
