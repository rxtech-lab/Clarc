import Foundation
import RxAgentVoice
import RxCodeCore
import RxCodeSync
import os

@MainActor @Observable
final class DesktopVoiceCallHost {
    private weak var sync: MobileSyncService?
    private var ledger = VoiceCallLedger()
    private var expiry: Task<Void, Never>?
    private var cancelledDials: [String: [UUID: Date]] = [:]
    #if DEBUG
    private var heldAnswerID: UUID?
    private var heldAnswerPeers: [String] = []

    func holdAnswersForTesting(_ id: UUID) {
        guard active?.invitation.id == id, active?.phase == .ringing else { return }
        heldAnswerID = id
        heldAnswerPeers = []
    }

    func releaseAnswersForTesting(_ id: UUID) {
        guard heldAnswerID == id else { return }
        let peers = heldAnswerPeers
        heldAnswerPeers = []
        heldAnswerID = nil
        for peer in peers { receive(.action(id: id, action: .answer), from: peer) }
    }
    #endif
    private(set) var active: VoiceCallState?
    private(set) var lastEnded: VoiceCallState?
    var resolveTitle: ((VoiceCallConversation) -> String?)?
    var onChange: ((VoiceCallState) -> Void)?
    var deliverInvitation: ((VoiceCallInvitation, Set<String>) async -> Void)?
    private(set) var media: DesktopPairedCall?

    init(sync: MobileSyncService) { self.sync = sync }

    func install(workspaces: WorkspaceManager, recognizer: (any SpeechRecognizing)? = nil) {
        guard media == nil, let sync else { return }
        let runtime = DesktopPairedCall(workspaces: workspaces, host: self, sync: sync, recognizer: recognizer)
        media = runtime
        resolveTitle = { runtime.resolve($0)?.1 }
        onChange = { runtime.changed($0) }
        deliverInvitation = { [weak self] invite, recipients in await self?.deliver(invite, to: recipients) }
        retryPushRevocations()
    }

    private func deliver(_ invite: VoiceCallInvitation, to recipients: Set<String>) async {
        guard let sync else { return }
        await withTaskGroup(of: Void.self) { group in
            for recipient in recipients {
                group.addTask { @MainActor [weak self] in
                    guard let self, let state = active, state.invitation.id == invite.id,
                          state.phase(for: recipient) == .ringing, allowedEndpoints(for: invite.conversation).contains(recipient),
                          let device = sync.pairedDevices.first(where: { $0.pubkeyHex == recipient }),
                          let id = device.voiceCalls?.incomingRegistrationID else { return }
                    do {
                        let pair = try VoiceCallPushPair(id: id, identity: sync.identity, peer: recipient, isHost: true)
                        if let offer = device.voiceCalls?.pushToken {
                            do {
                                try await pair.register(token: offer.token, environment: offer.environment)
                            } catch {
                                if let app = media?.resolve(invite.conversation)?.0, let account = await app.rxAuth.accessToken() {
                                    try await pair.register(token: offer.token, environment: offer.environment, accountToken: account)
                                }
                            }
                        }
                        guard sync.pairedDevices.first(where: { $0.pubkeyHex == recipient })?.voiceCalls?.incomingRegistrationID == id else {
                            queuePushRevocation(id, endpoint: recipient)
                            return
                        }
                        guard let latest = active, latest.invitation.id == invite.id, latest.phase(for: recipient) == .ringing,
                              allowedEndpoints(for: invite.conversation).contains(recipient) else { return }
                        try await pair.deliver(invite)
                    } catch {
                        guard let current = active, current.invitation.id == invite.id, current.phase(for: recipient) == .ringing,
                              sync.pairedDevices.first(where: { $0.pubkeyHex == recipient })?.onlineState == .offline else { return }
                        if current.invitation.endpoints.subtracting(current.declined) == [recipient] { end(invite.id, reason: .failed) }
                        else { withdrawEndpoint(recipient, reason: .failed) }
                    }
                }
            }
        }
    }

    private let pushRemovalKey = "mobileSync.pendingHostVoicePushRemovals"

    private func queuePushRevocation(_ id: UUID, endpoint: String) {
        var pending = UserDefaults.standard.dictionary(forKey: pushRemovalKey) as? [String: String] ?? [:]
        pending[id.uuidString] = endpoint
        UserDefaults.standard.set(pending, forKey: pushRemovalKey)
        retryPushRevocations()
    }

    func retryPushRevocations() {
        guard let sync else { return }
        let pending = UserDefaults.standard.dictionary(forKey: pushRemovalKey) as? [String: String] ?? [:]
        for (key, endpoint) in pending {
            guard let id = UUID(uuidString: key), let pair = try? VoiceCallPushPair(id: id, identity: sync.identity, peer: endpoint, isHost: true) else { continue }
            Task {
                do {
                    try await pair.revoke()
                    var latest = UserDefaults.standard.dictionary(forKey: pushRemovalKey) as? [String: String] ?? [:]
                    latest.removeValue(forKey: key)
                    UserDefaults.standard.set(latest, forKey: pushRemovalKey)
                } catch { return }
            }
        }
    }

    var capabilities: VoiceCallCapabilities {
        VoiceCallCapabilities(outgoing: onChange != nil, incoming: onChange != nil && deliverInvitation != nil,
                              pet: media?.petTarget, echoesReconciliationID: true, canRegisterPhone: deliverInvitation != nil)
    }

    func allowedEndpoints(for conversation: VoiceCallConversation) -> Set<String> {
        guard capabilities.supports(.agent), let sync else { return [] }
        let agentMayCall = agentAllowsCalls(conversation)
        return Set(sync.pairedDevices.filter {
            $0.voiceCalls?.supports(.agent) == true && (agentMayCall || hasPermission(for: conversation, on: $0))
        }.map(\.pubkeyHex))
    }

    /// An agent's own conversation may ring every paired iPhone while the
    /// agent's "Call paired phones" setting is on. Other threads, including
    /// the agent's subagents, need the per-conversation grant.
    private func agentAllowsCalls(_ conversation: VoiceCallConversation) -> Bool {
        guard case let .thread(projectID, sessionID, _, _) = conversation,
              let app = media?.resolve(conversation)?.0,
              let owner = app.agentOwning(projectId: projectID), owner.role == .conversation else { return false }
        // A teammate's request is answered in the agent's project too, but it
        // isn't the user's chat.
        let label = app.allSessionSummaries.first { $0.id == app.resolveCurrentSessionId(sessionID) }?.threadLabel
        return owner.agent.callsPhone && label != AgentJob.collaborationThreadLabel
    }

    func hasPermission(for conversation: VoiceCallConversation, on device: PairedDevice) -> Bool {
        guard let grants = device.allowedCallConversations else { return false }
        if grants.contains(conversation) { return true }
        guard let legacy = unscopedThread(conversation), grants.contains(legacy),
              let (app, _) = media?.resolve(legacy) else { return false }
        return legacy.inWorkspace(app.activeWorkspace.id) == conversation
    }

    private func unscopedThread(_ conversation: VoiceCallConversation) -> VoiceCallConversation? {
        guard case let .thread(project, thread, provider, .some) = conversation else { return nil }
        return .thread(projectID: project, sessionID: thread, provider: provider)
    }

    func setPermission(_ allowed: Bool, for conversation: VoiceCallConversation, on device: PairedDevice) {
        guard let sync, let index = sync.pairedDevices.firstIndex(where: {
            $0.pubkeyHex == device.pubkeyHex && $0.pairedAt == device.pairedAt
        }) else { return }
        let previous = sync.pairedDevices[index].allowedCallConversations ?? []
        var grants = previous
        if allowed {
            guard capabilities.supports(.agent), supports(.agent, peer: device.pubkeyHex) else { return }
            grants.insert(conversation)
        } else { grants.remove(conversation) }
        if let legacy = unscopedThread(conversation) { grants.remove(legacy) }
        guard grants != previous else { return }
        sync.pairedDevices[index].allowedCallConversations = grants.isEmpty ? nil : grants
        sync.savePairedDevices()
        if !allowed, let invite = active?.invitation, invite.origin == .agent, invite.conversation == conversation {
            withdrawEndpoint(device.pubkeyHex, reason: .cancelled)
        }
    }

    func inviteAgent(_ conversation: VoiceCallConversation) -> VoiceCallInvitation? {
        guard active == nil, media?.available == true, capabilities.supports(.agent),
              let sync, let title = resolveTitle?(conversation) else { return nil }
        let eligible = allowedEndpoints(for: conversation)
        guard !eligible.isEmpty else { return nil }
        var agentProfileID: UUID?
        if case let .thread(projectID, _, _, _) = conversation {
            agentProfileID = media?.resolve(conversation)?.0.agentOwning(projectId: projectID)?.agent.id
        }
        let invite = VoiceCallInvitation(origin: .agent, host: sync.localPublicKeyHex, endpoints: eligible,
                                         conversation: conversation, title: title, expiresAt: Date.now.addingTimeInterval(45),
                                         agentProfileID: agentProfileID)
        guard let state = ledger.invite(invite) else { return nil }
        publish(state)
        Task { [weak self] in
            guard let self, let current = active, current.invitation.id == invite.id, current.phase == .ringing else { return }
            let recipients = invite.endpoints.intersection(allowedEndpoints(for: conversation)).subtracting(current.declined)
            if !recipients.isEmpty { await deliverInvitation?(invite, recipients) }
        }
        return invite
    }

    func receive(_ control: VoiceCallControl, from peer: String) {
        switch control {
        case .dial(let invite):
            guard supports(.phone, peer: peer), invite.origin == .phone, invite.host == sync?.localPublicKeyHex,
                  invite.endpoints == [peer] else { return }
            if let previous = ledger.state(for: invite.id) {
                guard previous.invitation == invite else { return }
                publish(previous, replyTo: peer)
                return
            }
            let reason: VoiceCallEndReason?
            if cancelledDials[peer]?[invite.id].map({ $0 > .now }) == true { reason = .cancelled }
            else if active != nil || media?.available == false { reason = .busy }
            else if !capabilities.outgoing || !canDial(invite) { reason = .failed }
            else { reason = nil }
            guard var state = ledger.invite(invite) else {
                send(.unavailable(id: invite.id, reason: .failed), origin: .phone, to: peer)
                return
            }
            if let reason { state = ledger.finish(invite.id, reason: reason) ?? state }
            else { state = ledger.apply(.answer, id: invite.id, from: peer) ?? state }
            publish(state, replyTo: peer)
        case .action(let id, let action, let reconciliationID):
            #if DEBUG
            if action == .answer, heldAnswerID == id, active?.invitation.id == id, active?.phase == .ringing,
               active?.invitation.endpoints.contains(peer) == true {
                if !heldAnswerPeers.contains(peer) { heldAnswerPeers.append(peer) }
                return
            }
            #endif
            guard let state = ledger.state(for: id) else {
                guard supports(.phone, peer: peer) || supports(.agent, peer: peer) else { return }
                // The end may have overtaken the initial dial during a path change.
                if action == .end {
                    cancelledDials[peer, default: [:]] = (cancelledDials[peer] ?? [:]).filter { $0.value > .now }
                    cancelledDials[peer]?[id] = Date.now.addingTimeInterval(VoiceCallLedger.maximumInviteLifetime)
                }
                send(.unavailable(id: id, reason: .failed), origin: supports(.phone, peer: peer) ? .phone : .agent, to: peer)
                return
            }
            guard canExchangeState(for: state, with: peer),
                  let next = ledger.apply(action, id: id, from: peer) else { return }
            publish(next, replyTo: peer, reconciliationID: action == .reconcile ? reconciliationID : nil)
        case .unavailable, .state:
            return
        }
    }

    /// A thread is identified by its ID; its title can be renamed or shown as the agent's name on the phone.
    /// A pet's title also names its location, so a mismatch means the phone is calling an outdated target.
    private func canDial(_ invite: VoiceCallInvitation) -> Bool {
        guard let title = resolveTitle?(invite.conversation) else { return false }
        if case .thread = invite.conversation { return true }
        return title == invite.title
    }

    func end(_ id: UUID, reason: VoiceCallEndReason = .cancelled) {
        guard let next = ledger.finish(id, reason: reason) else { return }
        publish(next)
    }

    func removeEndpoint(_ peer: String) {
        if let id = sync?.pairedDevices.first(where: { $0.pubkeyHex == peer })?.voiceCalls?.incomingRegistrationID {
            queuePushRevocation(id, endpoint: peer)
        }
        cancelledDials.removeValue(forKey: peer)
        withdrawEndpoint(peer, reason: .unpaired)
    }

    private func withdrawEndpoint(_ peer: String, reason: VoiceCallEndReason) {
        guard let active, active.invitation.endpoints.contains(peer) else { return }
        switch active.phase {
        case .accepted(let winner) where winner == peer:
            end(active.invitation.id, reason: reason)
        case .ringing:
            if let next = ledger.apply(.decline, id: active.invitation.id, from: peer) { publish(next) }
        default: break
        }
    }

    private func supports(_ origin: VoiceCallOrigin, peer: String) -> Bool {
        sync?.pairedDevices.first { $0.pubkeyHex == peer }?.voiceCalls?.supports(origin) == true
    }

    private func canExchangeState(for state: VoiceCallState, with peer: String) -> Bool {
        // PushKit can rotate a token mid-call. A bound endpoint still needs the final state.
        state.invitation.endpoints.contains(peer) &&
            sync?.pairedDevices.first { $0.pubkeyHex == peer }?.voiceCalls?.version == 1
    }

    private func publish(_ state: VoiceCallState, replyTo peer: String? = nil, reconciliationID: UUID? = nil) {
        let invite = state.invitation
        let changed: Bool
        if case .ended = state.phase { changed = active?.invitation.id == invite.id }
        else { changed = active != state && (active == nil || active?.invitation.id == invite.id) }
        if changed {
            if case .ended = state.phase {
                lastEnded = state
                active = nil
            } else { active = state }
            expiry?.cancel()
            if state.phase == .ringing {
                expiry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, invite.expiresAt.timeIntervalSinceNow)))
                    guard !Task.isCancelled, let self, let latest = self.ledger.state(for: invite.id) else { return }
                    self.publish(latest)
                }
            }
            onChange?(state)
            Logger(subsystem: "app.rxlab.flowcy.code", category: "VoiceCall").info("Host call \(invite.id, privacy: .public) revision \(state.revision) phase \(String(describing: state.phase), privacy: .public)")
        }
        for endpoint in invite.endpoints where changed || endpoint == peer {
            let snapshot = endpoint == peer && reconciliationID != nil ? state.replying(to: reconciliationID) : state
            send(.state(snapshot), origin: invite.origin, to: endpoint)
        }
    }

    private func send(_ control: VoiceCallControl, origin: VoiceCallOrigin, to peer: String) {
        Task { [weak self] in
            guard let self else { return }
            if case .state(let state) = control {
                guard canExchangeState(for: state, with: peer) else { return }
            } else if !supports(origin, peer: peer) { return }
            await sync?.send(.voiceCall(control), toHex: peer)
        }
    }
}
