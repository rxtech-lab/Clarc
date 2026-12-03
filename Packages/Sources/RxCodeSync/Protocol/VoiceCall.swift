import Foundation
import RxCodeCore

/// Directions are relative to the phone, on both sides of a pairing.
public struct VoiceCallCapabilities: Codable, Hashable, Sendable {
    public let version: Int
    public let outgoing: Bool
    public let incoming: Bool
    public let pet: VoiceCallTarget?
    public let echoesReconciliationID: Bool?
    public let incomingRegistrationID: UUID?
    public let canRegisterPhone: Bool?
    public let pushToken: PushToken?

    /// Sent only to a paired Mac that offered to register the phone with Flowcy.
    public struct PushToken: Codable, Hashable, Sendable {
        public let token: Data
        public let environment: String
        public init(token: Data, environment: String) {
            self.token = token
            self.environment = environment
        }
    }

    public init(outgoing: Bool, incoming: Bool, version: Int = 1, pet: VoiceCallTarget? = nil,
                echoesReconciliationID: Bool? = nil, incomingRegistrationID: UUID? = nil,
                canRegisterPhone: Bool? = nil, pushToken: PushToken? = nil) {
        self.version = version
        self.outgoing = outgoing
        self.incoming = incoming
        self.pet = pet
        self.echoesReconciliationID = echoesReconciliationID
        self.incomingRegistrationID = incomingRegistrationID
        self.canRegisterPhone = canRegisterPhone
        self.pushToken = pushToken
    }

    public func supports(_ origin: VoiceCallOrigin) -> Bool {
        version == 1 && (origin == .phone ? outgoing : incoming)
    }
}

public enum VoiceCallConversation: Codable, Hashable, Sendable {
    case pet(scope: String)
    case thread(projectID: UUID, sessionID: String, provider: AgentProvider, workspaceID: String? = nil)

    /// Earlier peers identify a thread by its project, native session, and provider alone.
    public func inWorkspace(_ id: String) -> Self? {
        guard case let .thread(project, session, provider, workspace) = self else { return self }
        guard workspace == nil || workspace == id else { return nil }
        return .thread(projectID: project, sessionID: session, provider: provider, workspaceID: id)
    }
}

public struct VoiceCallTarget: Codable, Hashable, Sendable {
    public var agentProfileID: UUID?
    public let conversation: VoiceCallConversation
    public let title: String
    public init(conversation: VoiceCallConversation, title: String, agentProfileID: UUID? = nil) {
        self.agentProfileID = agentProfileID
        self.conversation = conversation
        self.title = title
    }
}

public enum VoiceCallOrigin: String, Codable, Sendable {
    case phone, agent
}

/// Artwork for the in-app call screen, available independently of the active agent hub.
public struct VoiceCallAvatar: Codable, Equatable, Sendable {
    public let symbol: String
    public let colorHex: String
    public let png: Data?

    public init(symbol: String, colorHex: String, png: Data?) {
        self.symbol = symbol
        self.colorHex = colorHex
        self.png = png.flatMap { $0.count <= AgentHubAgent.maximumAvatarBytes ? $0 : nil }
    }
}

public struct VoiceCallInvitation: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let origin: VoiceCallOrigin
    public let host: String
    public let endpoints: Set<String>
    public var agentProfileID: UUID?
    public let conversation: VoiceCallConversation
    public let avatar: VoiceCallAvatar?
    public let title: String
    public let expiresAt: Date

    public init(id: UUID = UUID(), origin: VoiceCallOrigin, host: String, endpoints: Set<String>,
                conversation: VoiceCallConversation, title: String, expiresAt: Date, agentProfileID: UUID? = nil,
                avatar: VoiceCallAvatar? = nil) {
        self.avatar = avatar
        self.id = id
        self.origin = origin
        self.host = host
        self.endpoints = endpoints
        self.agentProfileID = agentProfileID
        self.conversation = conversation
        self.title = title
        self.expiresAt = expiresAt
    }
}

public enum VoiceCallEndReason: String, Codable, Sendable {
    case cancelled, declined, expired, hungUp, answeredElsewhere, failed, unpaired, busy
}

public enum VoiceCallPhase: Codable, Equatable, Sendable {
    case ringing
    case accepted(endpoint: String)
    case ended(VoiceCallEndReason)
}

public struct VoiceCallState: Codable, Equatable, Sendable {
    public let invitation: VoiceCallInvitation
    public fileprivate(set) var phase: VoiceCallPhase = .ringing
    public fileprivate(set) var revision: UInt64 = 1
    public fileprivate(set) var declined: Set<String> = []
    public fileprivate(set) var selectedEndpoint: String?
    public private(set) var reconciliationID: UUID?

    /// Only the requesting endpoint receives this correlation ID. The ledger retains the original state.
    public func replying(to reconciliationID: UUID?) -> Self {
        var reply = self
        reply.reconciliationID = reconciliationID
        return reply
    }

    public func phase(for endpoint: String) -> VoiceCallPhase {
        if declined.contains(endpoint) { return .ended(.declined) }
        if let selectedEndpoint, selectedEndpoint != endpoint { return .ended(.answeredElsewhere) }
        return phase
    }
}

public enum VoiceCallAction: String, Codable, Sendable {
    case answer, decline, end, reconcile
}

/// The encrypted envelope authenticates the sender. Only the host sends state.
public enum VoiceCallControl: Codable, Equatable, Sendable {
    case dial(VoiceCallInvitation)
    case action(id: UUID, action: VoiceCallAction, reconciliationID: UUID? = nil)
    case state(VoiceCallState)
    case unavailable(id: UUID, reason: VoiceCallEndReason)
}

/// Mutate synchronously on the host's serial executor, before any network or media await.
public struct VoiceCallLedger: Sendable {
    public static let maximumInviteLifetime: TimeInterval = 60
    private struct Entry: Sendable {
        var state: VoiceCallState
        var forgetAfter: Date?
    }
    private var calls: [UUID: Entry] = [:]

    public init() {}

    public mutating func invite(_ invite: VoiceCallInvitation, now: Date = .now) -> VoiceCallState? {
        prune(now)
        if let previous = calls[invite.id] {
            guard previous.state.invitation == invite else { return nil }
            return state(for: invite.id, now: now)
        }
        guard !invite.endpoints.isEmpty, !invite.host.isEmpty, !invite.endpoints.contains(invite.host),
              invite.origin != .phone || invite.endpoints.count == 1,
              invite.expiresAt.timeIntervalSince(now) <= Self.maximumInviteLifetime else { return nil }
        calls[invite.id] = Entry(state: VoiceCallState(invitation: invite))
        return state(for: invite.id, now: now)
    }

    public mutating func state(for id: UUID, now: Date = .now) -> VoiceCallState? {
        prune(now)
        guard let entry = calls[id] else { return nil }
        if entry.state.phase == .ringing, now >= entry.state.invitation.expiresAt {
            return finish(id, reason: .expired, now: now)
        }
        return entry.state
    }

    @discardableResult
    public mutating func apply(_ action: VoiceCallAction, id: UUID, from sender: String, now: Date = .now) -> VoiceCallState? {
        guard var state = state(for: id, now: now), state.invitation.endpoints.contains(sender) else { return nil }
        switch (action, state.phase) {
        case (.answer, .ringing) where !state.declined.contains(sender):
            state.phase = .accepted(endpoint: sender)
            state.selectedEndpoint = sender
        case (.decline, .ringing), (.end, .ringing):
            guard state.declined.insert(sender).inserted else { return state }
            if state.declined == state.invitation.endpoints {
                return finish(id, reason: state.invitation.origin == .phone && action == .end ? .cancelled : .declined, now: now)
            }
        case (.end, .accepted(let winner)) where winner == sender:
            return finish(id, reason: .hungUp, now: now)
        default:
            return state
        }
        state.revision += 1
        calls[id]?.state = state
        return state
    }

    @discardableResult
    public mutating func finish(_ id: UUID, reason: VoiceCallEndReason, now: Date = .now) -> VoiceCallState? {
        guard var entry = calls[id] else { return nil }
        if case .ended = entry.state.phase { return entry.state }
        if entry.state.phase == .ringing, now >= entry.state.invitation.expiresAt {
            entry.state.phase = .ended(.expired)
        } else {
            entry.state.phase = .ended(entry.state.selectedEndpoint != nil && reason == .cancelled ? .hungUp : reason)
        }
        entry.state.revision += 1
        entry.forgetAfter = max(now, entry.state.invitation.expiresAt).addingTimeInterval(Self.maximumInviteLifetime)
        calls[id] = entry
        return entry.state
    }

    private mutating func prune(_ now: Date) {
        calls = calls.filter { $0.value.forgetAfter.map { now < $0 } ?? true }
    }
}
