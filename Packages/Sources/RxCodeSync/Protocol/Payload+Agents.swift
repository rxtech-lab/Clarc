import Foundation
import RxCodeCore

// MARK: - Agent hub

/// One agent as the phone's Chat tab lists it.
public struct AgentHubAgent: Codable, Sendable, Equatable, Identifiable {
    public static let maximumAvatarBytes = 48 * 1024
    public private(set) var avatarPNG: Data?
    /// Custom pet animation, three frames across each of the eight desktop motion rows.
    public private(set) var petSpritePNG: Data?
    public let petActivity: AgentActivitySnapshot?
    /// The paired phone fetches this immutable model separately from the thumbnail.
    public let petModelID: String?
    public let petReaction: PetReaction?
    public let petCustomPoses: [String]?
    public var capacities: [String]?
    public var profile: AgentProfile
    /// "Opus · high" style label of the agent's model.
    public var modelLabel: String
    /// The agent's conversation thread, when it has one.
    public var primarySessionId: String?
    public var lastMessagePreview: String?
    public var lastActivityAt: Date?
    public var isStreaming: Bool
    /// The agent finished a reply nobody has read yet.
    public var hasUnread: Bool
    /// A computer-use tool is running in one of the agent's threads, so the
    /// live screen is worth watching.
    public var isUsingComputer: Bool

    public var id: UUID { profile.id }

    public init(
        profile: AgentProfile,
        modelLabel: String,
        primarySessionId: String? = nil,
        lastMessagePreview: String? = nil,
        lastActivityAt: Date? = nil,
        isStreaming: Bool = false,
        hasUnread: Bool = false,
        avatarPNG: Data? = nil,
        petSpritePNG: Data? = nil,
        petActivity: AgentActivitySnapshot? = nil,
        petModelID: String? = nil,
        petReaction: PetReaction? = nil,
        petCustomPoses: [String]? = nil,
        isUsingComputer: Bool = false,
        capacities: [String]? = nil
    ) {
        self.capacities = capacities
        self.avatarPNG = avatarPNG.flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        self.petActivity = petActivity
        self.petModelID = petModelID
        self.petReaction = petReaction
        self.petCustomPoses = petCustomPoses
        self.petSpritePNG = petSpritePNG.flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        self.profile = profile
        self.modelLabel = modelLabel
        self.primarySessionId = primarySessionId
        self.lastMessagePreview = lastMessagePreview
        self.lastActivityAt = lastActivityAt
        self.isStreaming = isStreaming
        self.hasUnread = hasUnread
        self.isUsingComputer = isUsingComputer
    }

    private enum CodingKeys: String, CodingKey {
        case petModelID, petReaction, petCustomPoses
        case capacities, avatarPNG, petSpritePNG, petActivity, profile, modelLabel, primarySessionId, lastMessagePreview, lastActivityAt, isStreaming, hasUnread, isUsingComputer
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        avatarPNG = (try? c.decode(Data.self, forKey: .avatarPNG)).flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        petModelID = try? c.decode(String.self, forKey: .petModelID)
        petReaction = try? c.decode(PetReaction.self, forKey: .petReaction)
        petCustomPoses = try? c.decode([String].self, forKey: .petCustomPoses)
        petActivity = try? c.decode(AgentActivitySnapshot.self, forKey: .petActivity)
        petSpritePNG = (try? c.decode(Data.self, forKey: .petSpritePNG)).flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        capacities = try c.decodeIfPresent([String].self, forKey: .capacities)
        profile = try c.decode(AgentProfile.self, forKey: .profile)
        modelLabel = (try? c.decodeIfPresent(String.self, forKey: .modelLabel)) ?? ""
        primarySessionId = try? c.decodeIfPresent(String.self, forKey: .primarySessionId)
        lastMessagePreview = try? c.decodeIfPresent(String.self, forKey: .lastMessagePreview)
        lastActivityAt = try? c.decodeIfPresent(Date.self, forKey: .lastActivityAt)
        isStreaming = (try? c.decodeIfPresent(Bool.self, forKey: .isStreaming)) ?? false
        hasUnread = (try? c.decodeIfPresent(Bool.self, forKey: .hasUnread)) ?? false
        isUsingComputer = (try? c.decodeIfPresent(Bool.self, forKey: .isUsingComputer)) ?? false
    }
}

/// An event agents can follow, as the app's Events screens list it.
public struct AgentHookInfo: Codable, Sendable, Equatable, Identifiable {
    /// Stable name, as listed in `AgentProfile.hookSubscriptions`.
    public let name: String
    public let title: String
    public let summary: String
    public let systemImage: String

    public var id: String { name }

    public init(name: String, title: String, summary: String, systemImage: String) {
        self.name = name
        self.title = title
        self.summary = summary
        self.systemImage = systemImage
    }
}

/// Everything the phone shows about the Mac's agents.
public struct AgentHubSnapshot: Codable, Sendable, Equatable {
    public var workspaceID: String?
    public var projectGroups: [ProjectGroup]?
    public var groupContacts: [GroupMember]?
    public var agents: [AgentHubAgent]
    public var memory: [AgentMemoryNote]
    public var jobs: [AgentJob]
    /// Schedules owned by agents.
    public var schedules: [ScheduledTask]
    public var remoteAccess: AgentRemoteAccessPolicy
    /// Whether the Mac granted Screen Recording and Accessibility, which live
    /// screen sharing and remote control need.
    public var canCaptureScreen: Bool
    public var canControlInput: Bool
    /// Events agents can follow. `nil` from a Mac that predates them.
    public var hooks: [AgentHookInfo]?
    /// Whether sending a message again with the same ID is safe. `nil` from a
    /// Mac that would pass it to the agent twice.
    public var recognizesRepeatedMessages: Bool?
    /// Whether this desktop can publish its personal Agent transcripts to the relay.
    public var supportsAgentRelay: Bool?
    /// A tag for comparing signed-in accounts inside the encrypted hub.
    public var agentRelayAccountTag: String?

    public init(
        workspaceID: String? = nil,
        agents: [AgentHubAgent] = [],
        memory: [AgentMemoryNote] = [],
        jobs: [AgentJob] = [],
        schedules: [ScheduledTask] = [],
        remoteAccess: AgentRemoteAccessPolicy = AgentRemoteAccessPolicy(),
        canCaptureScreen: Bool = false,
        canControlInput: Bool = false,
        hooks: [AgentHookInfo]? = nil,
        recognizesRepeatedMessages: Bool? = nil,
        supportsAgentRelay: Bool? = nil,
        agentRelayAccountTag: String? = nil
    ) {
        self.workspaceID = workspaceID
        self.agents = agents
        self.memory = memory
        self.jobs = jobs
        self.schedules = schedules
        self.remoteAccess = remoteAccess
        self.canCaptureScreen = canCaptureScreen
        self.canControlInput = canControlInput
        self.hooks = hooks
        self.recognizesRepeatedMessages = recognizesRepeatedMessages
        self.supportsAgentRelay = supportsAgentRelay
        self.agentRelayAccountTag = agentRelayAccountTag
    }

    private enum CodingKeys: String, CodingKey {
        case projectGroups, groupContacts
        case workspaceID, agents, memory, jobs, schedules, remoteAccess, canCaptureScreen, canControlInput, hooks
        case recognizesRepeatedMessages, supportsAgentRelay, agentRelayAccountTag
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectGroups = try? c.decodeIfPresent([ProjectGroup].self, forKey: .projectGroups)
        groupContacts = try? c.decodeIfPresent([GroupMember].self, forKey: .groupContacts)
        workspaceID = try? c.decode(String.self, forKey: .workspaceID)
        agents = (try? c.decodeIfPresent([AgentHubAgent].self, forKey: .agents)) ?? []
        memory = (try? c.decodeIfPresent([AgentMemoryNote].self, forKey: .memory)) ?? []
        jobs = (try? c.decodeIfPresent([AgentJob].self, forKey: .jobs)) ?? []
        schedules = (try? c.decodeIfPresent([ScheduledTask].self, forKey: .schedules)) ?? []
        remoteAccess = (try? c.decodeIfPresent(AgentRemoteAccessPolicy.self, forKey: .remoteAccess)) ?? AgentRemoteAccessPolicy()
        canCaptureScreen = (try? c.decodeIfPresent(Bool.self, forKey: .canCaptureScreen)) ?? false
        canControlInput = (try? c.decodeIfPresent(Bool.self, forKey: .canControlInput)) ?? false
        hooks = try? c.decodeIfPresent([AgentHookInfo].self, forKey: .hooks)
        recognizesRepeatedMessages = try? c.decodeIfPresent(Bool.self, forKey: .recognizesRepeatedMessages)
        supportsAgentRelay = try? c.decodeIfPresent(Bool.self, forKey: .supportsAgentRelay)
        agentRelayAccountTag = try? c.decodeIfPresent(String.self, forKey: .agentRelayAccountTag)
    }

    public func agent(id: UUID) -> AgentHubAgent? { agents.first { $0.id == id } }
    public func agent(for call: VoiceCallInvitation) -> AgentHubAgent? {
        guard case let .thread(_, session, _, workspace) = call.conversation,
              workspace == nil || workspaceID == nil || workspace == workspaceID else { return nil }
        if let id = call.agentProfileID { return agent(id: id) }
        let matches = agents.filter { $0.primarySessionId == session }
        return matches.count == 1 ? matches[0] : nil
    }

    public func memory(for agentId: UUID) -> [AgentMemoryNote] {
        memory.filter { $0.agentId == agentId }.sorted { $0.updatedAt > $1.updatedAt }
    }
    public func jobs(for agentId: UUID) -> [AgentJob] {
        jobs.filter { $0.agentId == agentId }.sorted { $0.createdAt > $1.createdAt }
    }
    public func schedules(for agentId: UUID) -> [ScheduledTask] {
        schedules.filter { $0.agentId == agentId }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Desktop → mobile: the current agent hub. Sent with every snapshot and
/// whenever an agent, note, job or schedule changes.
public struct AgentHubUpdatePayload: Codable, Sendable {
    public let snapshot: AgentHubSnapshot
    /// Monotonic per desktop launch, so a delayed older update is ignored.
    public let seq: UInt64?

    public init(snapshot: AgentHubSnapshot, seq: UInt64? = nil) {
        self.snapshot = snapshot
        self.seq = seq
    }
}

/// Mobile → desktop: one change or action in the agent hub.
public struct AgentRequestPayload: Codable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case refresh
        case projectGroup, groupDirectory
        case createAgent
        case avatarStudio
        case updateAgent
        case clearMessages
        case deleteMessage
        case deleteAgent
        /// Returns the agent's conversation thread, creating none.
        case openConversation
        /// Starts a fresh conversation thread for the next message.
        case newConversation
        /// Sends `text` to the agent's conversation, starting it when needed.
        case sendMessage
        case attachmentService
        case sendAttachment
        /// Creates a project thread with the supplied files on its first turn.
        case startThreadWithAttachments
        case fetchChatImage
        case fetchPetModel
        case addMemory
        case updateMemory
        case deleteMemory
        case memoryListScopes
        case memoryListCollections
        case memoryListDocuments
        case memoryReadGraph
        case memoryApplyGraph
        case upsertSchedule
        case deleteSchedule
        case setScheduleEnabled
        case runSchedule
        case cancelJob
        /// Sends an assignment's unconfirmed message again.
        case retryJobDelivery
        /// Starts or stops the agent following `hookName`, per `enabled`.
        case setHookEnabled
        /// An operation from a newer phone build.
        case unsupported

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Operation(rawValue: raw) ?? .unsupported
        }
    }

    public let clientRequestID: UUID
    public enum AvatarCommand: Codable, Sendable {
        case imageModels
        case generate(prompt: String, referenceID: String?)
        case design(prompt: String, referenceID: String?, images: [Data], poses: [String], single: String?)
        case approve(id: String)
        case resume(referenceID: String?)
        case status
        case save(lookID: String)
        case stop, close
    }

    public var avatarCommand: AvatarCommand?
    public var avatarSessionID: UUID?
    public var avatarFormat: String?
    public var avatarDesignerKey: String?
    public var avatarImageKey: String?
    public var groupCommand: GroupCommand?
    public let operation: Operation
    public var agent: AgentProfile?
    public var agentID: UUID?
    public var previousMessageClearID: UUID?
    public var text: String?
    public struct ChatImage: Codable, Sendable {
        public let sessionID: String
        public let messageID: UUID
        public let path: String
        public init(sessionID: String, messageID: UUID, path: String) {
            self.sessionID = sessionID
            self.messageID = messageID
            self.path = path
        }
    }
    /// Only registration and ticket operations cross the paired connection.
    public enum AttachmentServiceRequest: Codable, Sendable {
        case register(size: Int)
        case downloadURL(ticket: String)
        case discard(ticket: String)
    }
    public var attachmentService: AttachmentServiceRequest?
    public var chatImage: ChatImage?
    public var messageDeletion: AgentMessageDeletion?
    public var messageSessionID: String?
    public var attachments: [AgentAttachmentReference]?
    public var attachment: AgentAttachmentReference?
    public var newSession: NewSessionRequestPayload?
    public var memory: AgentMemoryNote?
    public var memoryID: UUID?
    public var memoryProjectID: UUID?
    public var memoryCollection: String?
    public var memoryPageToken: String?
    public var graphChange: AgentMemoryGraph.Change?
    public var schedule: ScheduledTask?
    public var scheduleID: UUID?
    public var enabled: Bool?
    public var jobID: UUID?
    public var hookName: String?
    public var referencedProjectIDs: [UUID]?
    public var referencedCloudProjectIDs: [String]?

    public init(
        clientRequestID: UUID = UUID(),
        operation: Operation,
        agent: AgentProfile? = nil,
        agentID: UUID? = nil,
        text: String? = nil,
        attachment: AgentAttachmentReference? = nil,
        attachments: [AgentAttachmentReference]? = nil,
        chatImage: ChatImage? = nil,
        messageDeletion: AgentMessageDeletion? = nil,
        messageSessionID: String? = nil,
        attachmentService: AttachmentServiceRequest? = nil,
        memory: AgentMemoryNote? = nil,
        memoryID: UUID? = nil,
        memoryProjectID: UUID? = nil,
        memoryCollection: String? = nil,
        memoryPageToken: String? = nil,
        graphChange: AgentMemoryGraph.Change? = nil,
        schedule: ScheduledTask? = nil,
        scheduleID: UUID? = nil,
        enabled: Bool? = nil,
        jobID: UUID? = nil,
        hookName: String? = nil,
        referencedProjectIDs: [UUID]? = nil,
        referencedCloudProjectIDs: [String]? = nil
    ) {
        self.clientRequestID = clientRequestID
        self.operation = operation
        self.agent = agent
        self.agentID = agentID
        self.attachmentService = attachmentService
        self.chatImage = chatImage
        self.messageDeletion = messageDeletion
        self.messageSessionID = messageSessionID
        self.attachments = attachments
        self.attachment = attachment
        self.text = text
        self.memory = memory
        self.memoryID = memoryID
        self.memoryProjectID = memoryProjectID
        self.memoryCollection = memoryCollection
        self.memoryPageToken = memoryPageToken
        self.graphChange = graphChange
        self.schedule = schedule
        self.scheduleID = scheduleID
        self.enabled = enabled
        self.jobID = jobID
        self.hookName = hookName
        self.referencedProjectIDs = referencedProjectIDs?.isEmpty == false ? referencedProjectIDs : nil
        self.referencedCloudProjectIDs = referencedCloudProjectIDs?.isEmpty == false ? referencedCloudProjectIDs : nil
    }
}

/// Desktop → mobile: how an `AgentRequestPayload` ended.
public struct AgentResultPayload: Codable, Sendable {
    public struct MemoryScopeOption: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String

        public init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }
    }

    public struct MemoryCatalog: Codable, Sendable {
        public let activeStore: String
        public let collections: [MemoryCollectionSummary]

        public init(activeStore: String, collections: [MemoryCollectionSummary]) {
            self.activeStore = activeStore
            self.collections = collections
        }
    }

    public let clientRequestID: UUID
    public var groups: [ProjectGroup]?
    public var members: [GroupMember]?
    public let ok: Bool
    public let error: String?
    public let agentID: UUID?
    /// The conversation thread a send or open resolved to.
    public let sessionID: String?

    public var attachment: AgentAttachmentReference?

    public var messageID: UUID?
    public var registration: AgentAttachmentTransfer.Registration?
    public var downloadURL: URL?
    public var memoryScopes: [MemoryScopeOption]?
    public var memoryCatalog: MemoryCatalog?
    public var memoryPage: MemoryDatabasePage?
    public var memoryGraph: AgentMemoryGraph?
    public var avatarImageModels: [String: String]?
    public var avatarCatalogError: String?
    public var avatarProgress: String?
    public var avatarLookID: String?
    public var avatarSpritePNG: Data?
    public var avatarDesign: AvatarDesign?
    public var avatarCustomPoses: [String]?

    public init(clientRequestID: UUID, ok: Bool, error: String? = nil, agentID: UUID? = nil, sessionID: String? = nil, attachment: AgentAttachmentReference? = nil) {
        self.attachment = attachment
        self.clientRequestID = clientRequestID
        self.ok = ok
        self.error = error
        self.agentID = agentID
        self.sessionID = sessionID
    }
}

// MARK: - Screen sharing and remote control

/// A display the phone can watch.
public struct ScreenShareDisplay: Codable, Sendable, Hashable, Identifiable {
    public let id: UInt32
    public let name: String
    /// Size in points.
    public let width: Int
    public let height: Int

    public init(id: UInt32, name: String, width: Int, height: Int) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
    }
}

/// Mobile → desktop: start, steer or stop watching the Mac's screen.
public struct ScreenShareRequestPayload: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case start
        case stop
        /// Sent while the viewer is open so the Mac ends abandoned sessions.
        case keepAlive
        case selectDisplay
        case setResolution
        case requestControl
        case releaseControl
        case unsupported

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Action(rawValue: raw) ?? .unsupported
        }
    }

    public let action: Action
    /// The session the action applies to. `nil` on `start`.
    public let sessionID: UUID?
    public let displayID: UInt32?
    /// Longest edge of a frame, in pixels.
    public let maxDimension: Int?
    public let adaptiveResolution: Bool?
    public let framesPerSecond: Double?
    /// The agent whose work the user is watching, for the Mac's indicator.
    public let agentID: UUID?

    public init(
        action: Action,
        sessionID: UUID? = nil,
        displayID: UInt32? = nil,
        maxDimension: Int? = nil,
        adaptiveResolution: Bool? = nil,
        framesPerSecond: Double? = nil,
        agentID: UUID? = nil
    ) {
        self.action = action
        self.sessionID = sessionID
        self.displayID = displayID
        self.maxDimension = maxDimension
        self.adaptiveResolution = adaptiveResolution
        self.framesPerSecond = framesPerSecond
        self.agentID = agentID
    }
}

/// Desktop → mobile: where a screen-sharing session stands.
public struct ScreenShareStatePayload: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case starting
        case active
        case stopped
        /// The Mac's Remote Access settings don't allow this.
        case denied
        case failed

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Status(rawValue: raw) ?? .failed
        }
    }

    public let sessionID: UUID?
    public let status: Status
    public let controlGranted: Bool
    public let displays: [ScreenShareDisplay]
    public let activeDisplayID: UInt32?
    /// Current longest-edge limit. Older hosts omit this field.
    public let captureMaxDimension: Int?
    public let targetFramesPerSecond: Int?
    public let message: String?

    public init(
        sessionID: UUID?,
        status: Status,
        controlGranted: Bool = false,
        displays: [ScreenShareDisplay] = [],
        activeDisplayID: UInt32? = nil,
        captureMaxDimension: Int? = nil,
        targetFramesPerSecond: Int? = nil,
        message: String? = nil
    ) {
        self.sessionID = sessionID
        self.status = status
        self.controlGranted = controlGranted
        self.displays = displays
        self.activeDisplayID = activeDisplayID
        self.captureMaxDimension = captureMaxDimension
        self.targetFramesPerSecond = targetFramesPerSecond
        self.message = message
    }
}

/// Desktop → mobile: one JPEG frame of the shared display.
public struct ScreenFramePayload: Codable, Sendable {
    public let sessionID: UUID
    public let seq: UInt64
    public let displayID: UInt32
    public let jpeg: Data
    /// Pixel size of the JPEG.
    public let width: Int
    public let height: Int
    /// Pointer position as fractions of the display, top-left origin.
    public let cursorX: Double?
    public let cursorY: Double?
    public let capturedAt: Date

    public init(
        sessionID: UUID,
        seq: UInt64,
        displayID: UInt32,
        jpeg: Data,
        width: Int,
        height: Int,
        cursorX: Double? = nil,
        cursorY: Double? = nil,
        capturedAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.seq = seq
        self.displayID = displayID
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.capturedAt = capturedAt
    }
}

/// Mobile → desktop: a frame arrived. The Mac keeps only a couple of frames in
/// flight, so a slow link drops frames instead of queueing seconds of video.
public struct ScreenFrameAckPayload: Codable, Sendable {
    public let sessionID: UUID
    public let seq: UInt64

    public init(sessionID: UUID, seq: UInt64) {
        self.sessionID = sessionID
        self.seq = seq
    }
}

/// Mobile → desktop: pointer and keyboard input for a session with control.
/// Coordinates are fractions of the shared display, top-left origin.
public struct RemoteInputPayload: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case click
        case doubleClick
        case rightClick
        case move
        case drag
        case scroll
        case text
        case key
        case unsupported

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .unsupported
        }
    }

    public let sessionID: UUID
    /// Increases per event so a duplicate delivery is applied once.
    public let seq: UInt64
    /// The display visible when the viewer generated this input.
    public let displayID: UInt32?
    public let kind: Kind
    public let x: Double?
    public let y: Double?
    public let toX: Double?
    public let toY: Double?
    /// Scroll distance in points; positive scrolls content up/left.
    public let deltaX: Double?
    public let deltaY: Double?
    public let text: String?
    /// A key combination such as `cmd+t` or `return`; see `RemoteKey`.
    public let key: String?

    public init(
        sessionID: UUID,
        seq: UInt64,
        kind: Kind,
        displayID: UInt32? = nil,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        deltaX: Double? = nil,
        deltaY: Double? = nil,
        text: String? = nil,
        key: String? = nil
    ) {
        self.sessionID = sessionID
        self.seq = seq
        self.displayID = displayID
        self.kind = kind
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.text = text
        self.key = key
    }

    /// Longest text a single event may type.
    public static let textLimit = 2000

    /// Whether every coordinate is a finite fraction and the text fits.
    public var isWellFormed: Bool {
        let fractions = [x, y, toX, toY].compactMap { $0 }
        guard fractions.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return false }
        let deltas = [deltaX, deltaY].compactMap { $0 }
        guard deltas.allSatisfy({ $0.isFinite && abs($0) <= 5000 }) else { return false }
        if let text, text.count > Self.textLimit { return false }
        switch kind {
        case .click, .doubleClick, .rightClick, .move: return x != nil && y != nil
        case .drag: return x != nil && y != nil && toX != nil && toY != nil
        case .scroll: return deltaX != nil || deltaY != nil
        case .text: return !(text ?? "").isEmpty
        case .key: return key.flatMap(RemoteKey.parse) != nil
        case .unsupported: return false
        }
    }
}
