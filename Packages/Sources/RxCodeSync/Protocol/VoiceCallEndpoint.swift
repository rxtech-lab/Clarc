import Foundation

/// Phone-side state for a single CallKit call. A new call gets a new instance.
public struct VoiceCallEndpoint: Sendable {
    public let id: UUID
    public let host: String
    public let endpoint: String
    public private(set) var invitation: VoiceCallInvitation?
    public private(set) var phase: VoiceCallPhase = .ringing
    public private(set) var audioActive = false
    private var revision: UInt64 = 0
    private enum Signaling: Equatable, Sendable { case confirmed, disconnected, awaiting(UUID?) }
    private var signaling: Signaling = .confirmed

    public init(id: UUID, host: String, endpoint: String, invitation: VoiceCallInvitation? = nil) {
        self.id = id
        self.host = host
        self.endpoint = endpoint
        self.invitation = invitation
    }

    public var hostConfirmed: Bool { signaling == .confirmed }
    public var needsReconciliationRequest: Bool { signaling == .disconnected }
    public var captureAllowed: Bool { hostConfirmed && audioActive && phase == .accepted(endpoint: endpoint) }

    public mutating func lostConnection() { signaling = .disconnected }

    public mutating func requestReconciliation(expectsEcho: Bool) -> UUID? {
        guard !hostConfirmed else { return nil }
        let id = expectsEcho ? UUID() : nil
        signaling = .awaiting(id)
        return id
    }

    @discardableResult
    public mutating func receive(_ control: VoiceCallControl, from sender: String, now: Date = .now) -> Bool {
        guard sender == host else { return false }
        if case .ended = phase { return false }
        switch control {
        case .state(let state):
            var bound = state.invitation
            // Older hosts echo only the original invitation fields.
            if bound.agentProfileID == nil { bound.agentProfileID = invitation?.agentProfileID }
            let confirmsRequest = signaling == .awaiting(state.reconciliationID)
            guard bound.id == id, bound.host == host, bound.endpoints.contains(endpoint),
                  invitation == nil || invitation == bound,
                  revision < state.revision || (confirmsRequest && revision == state.revision && state.phase(for: endpoint) == phase) else { return false }
            if confirmsRequest { signaling = .confirmed }
            invitation = bound
            revision = state.revision
            let next = state.phase(for: endpoint)
            // An accepted call can legitimately outlive its invitation. A delayed
            // ringing snapshot cannot extend the host's invitation window.
            phase = next == .ringing && now >= bound.expiresAt ? .ended(.expired) : next
        case .unavailable(let callID, let reason) where callID == id:
            phase = .ended(reason)
        default:
            return false
        }
        if case .ended = phase { audioActive = false }
        return true
    }

    public mutating func setAudioActive(_ active: Bool, for callID: UUID) {
        guard callID == id else { return }
        if case .ended = phase { return }
        audioActive = active
    }

    public mutating func end(_ reason: VoiceCallEndReason) {
        if case .ended = phase { return }
        phase = .ended(reason)
        audioActive = false
    }
}
