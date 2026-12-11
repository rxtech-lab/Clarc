import Foundation
import Observation
import RxAuthSwift
import RxCodeCore
import RxCodeSync

nonisolated struct AgentRelayDestination: Hashable {
    let sessionID: String
    let peer: String
    let pairedAt: Date
    let relayURL: URL
    let accountID: String
}

@MainActor
final class AgentRelayDelivery {
    struct Event {
        let id = UUID()
        let update: SessionUpdatePayload
        var requiresSnapshot = false

        static func gap(after update: SessionUpdatePayload) -> Event {
            Event(update: .init(sessionID: update.sessionID, kind: .statusChanged,
                                agentRelayRevision: update.agentRelayRevision), requiresSnapshot: true)
        }
    }

    // The currently attempted event is held by the drain. Its ID and contents
    // stay fixed across retries, even while fresher deltas arrive.
    static let maximumPendingCount = 64
    private(set) var pending: [Event] = []
    var task: Task<Void, Never>?

    func enqueue(_ event: Event) {
        if let previous = pending.last,
           let message = event.update.message, message.id == previous.update.message?.id {
            // Collapse adjacent versions of one bubble before its first send.
            // Preserve an append so a phone without the bubble can insert it.
            let update = event.update
            pending[pending.count - 1] = Event(update: .init(
                sessionID: update.sessionID, kind: previous.update.kind == .messageAppended ? .messageAppended : update.kind,
                message: message,
                isStreaming: update.isStreaming, agentRelayRevision: update.agentRelayRevision
            ))
        } else if pending.count >= Self.maximumPendingCount, let previous = pending.last {
            // Bound buffering during an outage and explicitly tell replay clients
            // that the retained events no longer cover the whole transcript.
            pending = [.gap(after: previous.update), event]
        } else {
            pending.append(event)
        }
    }

    func takeNext() -> Event? {
        pending.isEmpty ? nil : pending.removeFirst()
    }

    func recordFailedEvent(_ event: Event) {
        guard pending.first?.requiresSnapshot != true else { return }
        pending.insert(.gap(after: event.update), at: 0)
    }
}

extension AppState {
    var agentRelayAccountID: String? {
        let accountID = rxUser?.id
        return isSignedIn ? accountID : nil
    }

    func observeAgentRelayAccount(_ observationID: UUID) {
        let previousAccountID = agentRelayAccountID
        withObservationTracking {
            _ = agentRelayAccountID
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, agentRelayAuthObservationID == observationID else { return }
                if agentRelayAccountID != previousAccountID {
                    stopAgentRelayDeliveries()
                    scheduleAgentHubBroadcast()
                }
                observeAgentRelayAccount(observationID)
            }
        }
    }

    /// Match the same current conversation that `sendAgentHub` exposes in the
    /// Agent tab. A project, collaboration thread, or subagent cannot publish.
    func agentRelaySessionID(for sessionKey: String) -> String? {
        guard agentHubLoaded else { return nil }
        let resolvedID = resolveCurrentSessionId(sessionKey)
        guard let summary = allSessionSummaries.first(where: { $0.id == resolvedID }),
              summary.threadLabel != AgentJob.subagentThreadLabel,
              let agent = agentProfile(id: summary.projectId),
              agentConversationSummary(agent)?.id == resolvedID else { return nil }
        return resolvedID
    }

    func agentRelayClient(for peer: String) -> SyncClient? {
        let sync = MobileSyncService.shared
        guard let device = sync.pairedDevices.first(where: { $0.pubkeyHex == peer }),
              ["iOS", "iPadOS"].contains(device.platform) else { return nil }
        let client = sync.clientForPeer(peer)
        return client.supportsAgentMessageRelay ? client : nil
    }

    func publishAgentRelayMessage(
        sessionID: String, kind: SessionUpdatePayload.Kind, message: ChatMessage, previous: ChatMessage? = nil,
        isStreaming: Bool
    ) -> UInt64 {
        let revision = nextAgentRelayRevision()
        // Live token deltas still go over the paired socket. The first settled
        // revision materializes the bubble for a phone that missed those deltas.
        guard message.role != .assistant || !message.isStreaming else { return revision }
        let durableKind: SessionUpdatePayload.Kind = previous?.isStreaming == true ? .messageAppended : kind
        let update = SessionUpdatePayload(sessionID: sessionID, kind: durableKind, message: message,
                                          isStreaming: isStreaming, agentRelayRevision: revision)
        enqueueAgentRelayEvent(.init(update: update))
        return revision
    }

    func publishAgentRelayStreamFinished(sessionID: String) -> UInt64 {
        let revision = nextAgentRelayRevision()
        let update = SessionUpdatePayload(sessionID: sessionID, kind: .statusChanged, isStreaming: false,
                                          agentRelayRevision: revision)
        enqueueAgentRelayEvent(.init(update: update))
        return revision
    }

    func nextAgentRelayRevision() -> UInt64 {
        agentRelayRevision = max(agentRelayRevision &+ 1, UInt64(Date().timeIntervalSince1970 * 1_000_000))
        return agentRelayRevision
    }

    /// Provider session promotion changes the stream scope. Seed the new scope
    /// with recent bubbles, including any that were written under the old ID.
    func publishAgentRelaySessionRedirect(to sessionID: String) {
        guard !mobileSyncObservers.isEmpty, isSignedIn, let state = sessionStates[sessionID] else { return }
        let tail = state.messages.suffix(Self.mobileMessagePageSize)
        for message in tail {
            _ = publishAgentRelayMessage(sessionID: sessionID, kind: .messageAppended,
                message: messageWithPlanDecisions(message, summaries: state.planDecisionSummaries, hidesAgentPhotoArguments: true),
                isStreaming: state.isStreaming)
        }
    }

    /// A producer restart or workspace handoff can lose an in-flight append.
    /// Request one new baseline per destination when publishing the hub again.
    func publishAgentRelayRecovery(to peer: String, sessions: [String], accountID: String?) {
        let destinations: Set<AgentRelayDestination>
        if let accountID, let client = agentRelayClient(for: peer),
           let device = MobileSyncService.shared.pairedDevices.first(where: { $0.pubkeyHex == peer }) {
            destinations = Set(sessions.compactMap { sessionID in
                guard agentRelaySessionID(for: sessionID) == sessionID else { return nil }
                return AgentRelayDestination(sessionID: sessionID, peer: peer, pairedAt: device.pairedAt,
                                             relayURL: client.relayURL, accountID: accountID)
            })
        } else {
            destinations = []
        }
        let newDestinations = destinations.subtracting(agentRelayAnnouncedDestinations[peer] ?? [])
        agentRelayAnnouncedDestinations[peer] = destinations.isEmpty ? nil : destinations
        for destination in newDestinations {
            let update = SessionUpdatePayload(sessionID: destination.sessionID, kind: .statusChanged,
                                              agentRelayRevision: nextAgentRelayRevision())
            enqueueAgentRelayEvent(.init(update: update, requiresSnapshot: true), to: destination)
        }
    }

    func stopAgentRelayDeliveries() {
        for delivery in agentRelayDeliveries.values { delivery.task?.cancel() }
        agentRelayDeliveries.removeAll()
        agentRelayAnnouncedDestinations.removeAll()
    }

    private func enqueueAgentRelayEvent(_ event: AgentRelayDelivery.Event) {
        guard !mobileSyncObservers.isEmpty, let accountID = agentRelayAccountID else { return }
        // The paired phone may be offline. Its authenticated HTTPS stream is
        // independent of both WebSocket presence and direct LAN connectivity.
        for device in MobileSyncService.shared.pairedDevices {
            guard let client = agentRelayClient(for: device.pubkeyHex) else { continue }
            let destination = AgentRelayDestination(sessionID: event.update.sessionID, peer: device.pubkeyHex,
                pairedAt: device.pairedAt, relayURL: client.relayURL, accountID: accountID)
            enqueueAgentRelayEvent(event, to: destination)
        }
    }

    private func enqueueAgentRelayEvent(_ event: AgentRelayDelivery.Event, to destination: AgentRelayDestination) {
        let delivery = agentRelayDeliveries[destination] ?? AgentRelayDelivery()
        agentRelayDeliveries[destination] = delivery
        delivery.enqueue(event)
        guard delivery.task == nil else { return }
        delivery.task = Task { [weak self, weak delivery] in
            guard let self, let delivery else { return }
            await drainAgentRelayDelivery(delivery, to: destination)
        }
    }

    private func relayClient(for destination: AgentRelayDestination) -> SyncClient? {
        guard !Task.isCancelled, !mobileSyncObservers.isEmpty,
              agentRelayAccountID == destination.accountID,
              agentRelaySessionID(for: destination.sessionID) == destination.sessionID,
              MobileSyncService.shared.pairedDevices.contains(where: {
                  $0.pubkeyHex == destination.peer && $0.pairedAt == destination.pairedAt
              }), let client = agentRelayClient(for: destination.peer), client.relayURL == destination.relayURL else { return nil }
        return client
    }

    private func drainAgentRelayDelivery(_ delivery: AgentRelayDelivery, to destination: AgentRelayDestination) async {
        defer {
            if agentRelayDeliveries[destination] === delivery { agentRelayDeliveries[destination] = nil }
        }
        while let event = delivery.takeNext() {
            var delay = 1
            var shouldRefresh = false
            var attemptedRefresh = false
            while relayClient(for: destination) != nil {
                let token = await rxAuth.accessToken(forceRefresh: shouldRefresh)
                shouldRefresh = false
                guard let client = relayClient(for: destination) else { return }
                if let token {
                    do {
                        try await client.appendAgentMessage(event.update, toHex: destination.peer,
                            scope: destination.sessionID, eventID: event.id, token: token,
                            requiresSnapshot: event.requiresSnapshot)
                        break
                    } catch AgentRelayError.http(401) where !attemptedRefresh {
                        attemptedRefresh = true
                        shouldRefresh = true
                        continue
                    } catch AgentRelayError.invalidEvent where !event.requiresSnapshot {
                        delivery.recordFailedEvent(event)
                        break
                    } catch AgentRelayError.http(let status) where [400, 413].contains(status) && !event.requiresSnapshot {
                        delivery.recordFailedEvent(event)
                        break
                    } catch {
                        // The same ID also covers a response lost after the
                        // relay committed the event. Let legacy sync proceed.
                    }
                }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                delay = min(30, delay * 2)
            }
            guard relayClient(for: destination) != nil else { return }
        }
    }
}
