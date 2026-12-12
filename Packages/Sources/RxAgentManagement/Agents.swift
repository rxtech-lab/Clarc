import CoreGraphics
import Foundation

public enum AgentSection: CaseIterable, Sendable {
    case header, agent, workspace, resources, conversation, management
}

/// Only known IDs with an installed implementation can become actions.
public enum AgentCapacity: String, CaseIterable, Codable, Sendable, Identifiable {
    case chat, voiceChat, editAgent, setup, remoteDesktop, subagents, activity, memory, schedules, events, messages, notebook, email, mcp, stop, clearMessages, archiveAgent, deleteAgent
    public var id: Self { self }

    public var presentation: (title: String, symbol: String, section: AgentSection) {
        switch self {
        case .chat: ("Chat", "bubble.left", .workspace)
        case .voiceChat: ("Voice Chat", "phone", .header)
        case .editAgent: ("Edit Agent…", "slider.horizontal.3", .agent)
        case .setup: ("Setup", "checklist", .agent)
        case .remoteDesktop: ("View Remote Desktop", "display", .agent)
        case .subagents: ("Subagents", "person.2", .workspace)
        case .activity: ("Activity", "waveform.path.ecg", .workspace)
        case .memory: ("Memory", "brain", .workspace)
        case .schedules: ("Schedules", "calendar.badge.clock", .workspace)
        case .events: ("Events", "bell", .workspace)
        case .messages: ("Messages from Agent", "bell.badge", .workspace)
        case .notebook: ("Notebook", "book.closed", .resources)
        case .email: ("Email", "envelope", .resources)
        case .mcp: ("Tools & MCP", "powerplug", .resources)
        case .stop: ("Stop Exchange", "stop.circle", .conversation)
        case .clearMessages: ("Clear All Messages…", "trash", .management)
        case .archiveAgent: ("Archive Agent…", "archivebox", .management)
        case .deleteAgent: ("Delete Agent…", "trash", .management)
        }
    }

    public static let localDefaults: [Self] = [
        .chat, .editAgent, .voiceChat, .remoteDesktop, .subagents, .activity, .memory,
        .schedules, .events, .email, .messages, .clearMessages, .deleteAgent
    ]
    public static let legacyCloud: [Self] = [
        .chat, .editAgent, .setup, .memory, .schedules, .events, .notebook, .email, .mcp, .stop, .clearMessages
    ]
}

public struct AgentKey: Hashable, Sendable {
    public let provider, account, id: String

    public init(provider: String, account: String, id: String) {
        self.provider = provider
        self.account = account
        self.id = id
    }
}

@MainActor
public protocol AgentAvatar: Sendable {
    var cacheKey: AgentKey { get }
    var revision: String { get }
    var fallback: AvatarFallback { get }
    var generating: Bool { get }
    var appearance: AvatarAppearance { get }
    func asset(for pose: AvatarPose) async throws -> AvatarAsset?
}

public struct AvatarAppearance: Sendable {
    public let hue: Double
    public let saturation: Double
    public let accessory: String?

    public init(hue: Double = 0, saturation: Double = 1, accessory: String? = nil) {
        self.hue = hue
        self.saturation = saturation
        self.accessory = accessory
    }
}

public extension AgentAvatar {
    var appearance: AvatarAppearance { .init() }
}

public enum AvatarFallback: Sendable { case symbol(String), initials(String) }
public enum AvatarPose: String, Sendable { case idle, working, waiting, celebrating, failed }

/// The atlas may represent one fixed row or an animation spanning multiple rows.
public enum AvatarAsset: Sendable {
    case live2D(Live2DPreview)
    case portrait(CGImage)
    case frames([CGImage], interval: Double)
    case atlas(CGImage, columns: Int, rows: Int, row: Int?, count: Int, interval: Double)
}

@MainActor
public struct AgentAvatarSource: AgentAvatar {
    public let cacheKey: AgentKey
    public let revision: String
    public let fallback: AvatarFallback
    public let generating: Bool
    public let appearance: AvatarAppearance
    private let load: (AvatarPose) async throws -> AvatarAsset?

    public init(key: AgentKey, revision: String, fallback: AvatarFallback, generating: Bool = false,
                appearance: AvatarAppearance = .init(),
                load: @escaping @MainActor (AvatarPose) async throws -> AvatarAsset?) {
        self.cacheKey = key
        self.revision = revision
        self.fallback = fallback
        self.generating = generating
        self.appearance = appearance
        self.load = load
    }

    public func asset(for pose: AvatarPose) async throws -> AvatarAsset? { try await load(pose) }
}

@MainActor
public struct AgentOperations {
    public typealias Handler = @MainActor () -> Void
    private var handlers: [AgentCapacity: Handler] = [:]
    private var disabled: Set<AgentCapacity> = []

    public init() {}

    public mutating func register(_ feature: AgentCapacity, enabled: Bool = true, perform: @escaping Handler) {
        handlers[feature] = perform
        if enabled { disabled.remove(feature) } else { disabled.insert(feature) }
    }

    public func supports(_ feature: AgentCapacity) -> Bool { handlers[feature] != nil }
    public func enabled(_ feature: AgentCapacity) -> Bool { supports(feature) && !disabled.contains(feature) }

    fileprivate func invoke(_ feature: AgentCapacity) {
        if enabled(feature) { handlers[feature]?() }
    }
}

/// A snapshot is rebuilt when the host's observable profile or availability changes.
/// Operations enter the host's native navigation, confirmation or session flow.
@MainActor
public protocol AgentInterface: Sendable {
    var id: AgentKey { get }
    var name: String { get }
    var avatar: any AgentAvatar { get }
    var capacities: [AgentCapacity] { get }
    var operations: AgentOperations { get }
    func openChat()
    func startVoiceChat()
    func editAgent()
    func setup()
    func openRemoteDesktop()
    func subagents()
    func activity()
    func memory()
    func schedules()
    func events()
    func messages()
    func notebook()
    func email()
    func mcp()
    func stopExchange()
    func clearMessages()
    func archiveAgent()
    func deleteAgent()
}

public extension AgentInterface {
    func supports(_ feature: AgentCapacity) -> Bool {
        capacities.contains(feature) && operations.supports(feature)
    }

    func enabled(_ feature: AgentCapacity) -> Bool {
        supports(feature) && operations.enabled(feature)
    }

    func actions(in section: AgentSection) -> [AgentCapacity] {
        AgentCapacity.allCases.filter { $0.presentation.section == section && supports($0) }
    }

    func perform(_ feature: AgentCapacity) {
        guard enabled(feature) else { return }
        switch feature {
        case .chat: openChat()
        case .voiceChat: startVoiceChat()
        case .editAgent: editAgent()
        case .setup: setup()
        case .remoteDesktop: openRemoteDesktop()
        case .subagents: subagents()
        case .activity: activity()
        case .memory: memory()
        case .schedules: schedules()
        case .events: events()
        case .messages: messages()
        case .notebook: notebook()
        case .email: email()
        case .mcp: mcp()
        case .stop: stopExchange()
        case .clearMessages: clearMessages()
        case .archiveAgent: archiveAgent()
        case .deleteAgent: deleteAgent()
        }
    }

    private func run(_ feature: AgentCapacity) {
        if enabled(feature) { operations.invoke(feature) }
    }

    func openChat() { run(.chat) }
    func startVoiceChat() { run(.voiceChat) }
    func editAgent() { run(.editAgent) }
    func setup() { run(.setup) }
    func openRemoteDesktop() { run(.remoteDesktop) }
    func subagents() { run(.subagents) }
    func activity() { run(.activity) }
    func memory() { run(.memory) }
    func schedules() { run(.schedules) }
    func events() { run(.events) }
    func messages() { run(.messages) }
    func notebook() { run(.notebook) }
    func email() { run(.email) }
    func mcp() { run(.mcp) }
    func stopExchange() { run(.stop) }
    func clearMessages() { run(.clearMessages) }
    func archiveAgent() { run(.archiveAgent) }
    func deleteAgent() { run(.deleteAgent) }
}

@MainActor
public struct LocalAgent: AgentInterface {
    public let name: String
    public let avatar: any AgentAvatar
    public var id: AgentKey { avatar.cacheKey }
    public let capacities: [AgentCapacity]
    public let operations: AgentOperations

    public init(name: String, avatar: any AgentAvatar, capacities: [String]? = nil, operations: AgentOperations) {
        self.name = name
        self.avatar = avatar
        self.capacities = capacities?.compactMap(AgentCapacity.init(rawValue:)) ?? AgentCapacity.localDefaults
        self.operations = operations
    }
}

@MainActor
public struct CloudAgent: AgentInterface {
    public let name: String
    public let avatar: any AgentAvatar
    public var id: AgentKey { avatar.cacheKey }
    public let capacities: [AgentCapacity]
    public let operations: AgentOperations

    public init(name: String, avatar: any AgentAvatar, capacities: [String]? = nil, operations: AgentOperations) {
        self.name = name
        self.avatar = avatar
        self.capacities = capacities?.compactMap(AgentCapacity.init(rawValue:)) ?? AgentCapacity.legacyCloud
        self.operations = operations
    }
}
