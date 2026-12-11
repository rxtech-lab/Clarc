import Foundation
import RxAuthSwift
import RxCodeCore
import RxCodeSync
import UIKit

/// Identifies the selected paired Agent chat and the account serving its relay stream.
nonisolated struct MobileAgentRelayTarget: Equatable, Sendable {
    let session: String
    let peer: String
    let account: String
    let accountTag: String
    let relayURL: URL

    @MainActor
    init?(session: String, peer: String, account: String?, producerAccountTag: String?,
          relayURL: URL, isVisibleAgentChat: Bool, supportsRelay: Bool) {
        guard isVisibleAgentChat, supportsRelay, let account, !account.isEmpty, !session.isEmpty,
              !peer.isEmpty, !MobileDraftSessionID.isDraft(session) else { return nil }
        let accountTag = AgentRelayAccount.tag(for: account)
        guard producerAccountTag == accountTag else { return nil }
        self.session = session
        self.peer = peer
        self.account = account
        self.accountTag = accountTag
        self.relayURL = relayURL
    }
}

struct MobileAgentRelaySubscription {
    let target: MobileAgentRelayTarget
    let id = UUID()
    var readable = false
}

nonisolated struct MobileAgentRelayHistory: Codable, Equatable, Sendable {
    var account: String?
    var relayURL: URL?
    var cursor: String?
    var snapshotRevision: UInt64?
    var needsSnapshot = false
    var requiredSnapshotRevision: UInt64?
    var streamingRevision: UInt64?
    var messageRevisions: [UUID: UInt64] = [:]

    var canResume: Bool { cursor != nil && snapshotRevision != nil && !needsSnapshot }

    mutating func select(_ target: MobileAgentRelayTarget) {
        guard account != target.account || relayURL != target.relayURL else { return }
        let hadScope = account != nil || relayURL != nil
        account = target.account
        relayURL = target.relayURL
        cursor = nil
        if hadScope {
            snapshotRevision = nil
            requiredSnapshotRevision = nil
            streamingRevision = nil
            needsSnapshot = false
            messageRevisions.removeAll()
        }
    }

    func accepts(_ revision: UInt64, for id: UUID, replacing: Bool) -> Bool {
        if let previous = messageRevisions[id], revision <= previous { return false }
        if replacing, let snapshotRevision, revision <= snapshotRevision { return false }
        return true
    }

    mutating func acceptStreamingRevision(_ revision: UInt64) -> Bool {
        guard revision > max(streamingRevision ?? 0, snapshotRevision ?? 0) else { return false }
        streamingRevision = revision
        return true
    }

    /// The durable queue may contain messages that precede live pushes. Preserve
    /// the transcript's order for those while replaying equal timestamps in FIFO order.
    static func insert(_ message: ChatMessage, in messages: inout [ChatMessage]) {
        let index = messages.firstIndex { $0.timestamp > message.timestamp } ?? messages.endIndex
        messages.insert(message, at: index)
    }

    @discardableResult
    mutating func apply(_ page: AgentRelayPage, session: String, messages: inout [ChatMessage]) -> Bool {
        var shouldSettleStreaming = false
        if page.gap { needsSnapshot = true }
        for entry in page.entries {
            let update = entry.update
            guard update.sessionID == session, let revision = update.agentRelayRevision else { continue }
            if entry.requiresSnapshot {
                if snapshotRevision.map({ revision > $0 }) ?? true {
                    requiredSnapshotRevision = max(requiredSnapshotRevision ?? 0, revision)
                    needsSnapshot = true
                }
                continue
            }
            // A retained message can come from the middle of a turn. Apply
            // explicit completion only, without replaying a live haptic.
            if update.kind == .statusChanged, update.isStreaming == false, acceptStreamingRevision(revision) {
                shouldSettleStreaming = true
            }
            guard let message = update.message,
                  update.kind == .messageAppended || update.kind == .messageUpdated else { continue }
            let index = messages.firstIndex { $0.id == message.id }
            guard accepts(revision, for: message.id, replacing: index != nil) else { continue }
            messageRevisions[message.id] = revision
            if let index {
                let previous = messages[index]
                var merged = previous.isResponseComplete && !message.isResponseComplete ? previous : message
                merged.mergeAgentBubbleDeletions(previous.deletedAgentBubbles)
                merged.mergeAgentBubbleDeletions(message.deletedAgentBubbles)
                if previous.agentHasRead == true {
                    merged.agentHasRead = true
                    merged.agentReadAt = previous.agentReadAt ?? message.agentReadAt
                }
                messages[index] = merged
            } else {
                Self.insert(message, in: &messages)
            }
        }
        cursor = page.cursor.isEmpty ? nil : page.cursor
        return shouldSettleStreaming
    }
}

extension MobileAppState {
    /// The WebSocket still carries live updates and workspace state. Once the
    /// queue has a confirmed baseline, reconnect needs only workspace metadata.
    var hasActiveAgentRelayReplay: Bool {
        guard let subscription = agentRelaySubscription,
              subscription.readable,
              isCurrentAgentRelay(subscription) else { return false }
        return agentRelayHistory[subscription.target.session]?.canResume == true
    }

    func isCurrentAgentRelay(_ subscription: MobileAgentRelaySubscription) -> Bool {
        let target = subscription.target
        return agentRelaySubscription?.id == subscription.id && isPaired
            && pairedDesktopPubkey == target.peer && relayURL == target.relayURL
            && activeSessionID == target.session && agentHub.agentRelayAccountTag == target.accountTag
    }

    func followAgentRelay(_ target: MobileAgentRelayTarget) async {
        guard !Task.isCancelled, isPaired, pairedDesktopPubkey == target.peer, relayURL == target.relayURL,
              client.supportsAgentMessageRelay else { return }
        let subscription = MobileAgentRelaySubscription(target: target)
        agentRelaySubscription = subscription
        defer {
            if agentRelaySubscription?.id == subscription.id { agentRelaySubscription = nil }
        }

        let session = target.session
        let transport = client
        activeSessionID = session
        automaticHistorySessions.insert(session)
        await restoreThreadHistory(session: session, peer: target.peer)
        guard !Task.isCancelled, isCurrentAgentRelay(subscription) else { return }

        var history = agentRelayHistory[session] ?? MobileAgentRelayHistory()
        history.select(target)
        agentRelayHistory[session] = history
        let clock = ContinuousClock()
        var nextSnapshotAttempt = clock.now
        var requestedFallback = false
        var forceRefreshToken = false
        var didForceRefreshToken = false
        while !Task.isCancelled, isCurrentAgentRelay(subscription) {
            guard UIApplication.shared.applicationState == .active else {
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            let checkpoint = agentRelayHistory[session]
            if checkpoint?.snapshotRevision == nil || checkpoint?.needsSnapshot == true,
               clock.now >= nextSnapshotAttempt, await requestAgentRelayBaseline(for: subscription) {
                nextSnapshotAttempt = clock.now.advanced(by: .seconds(30))
            }
            guard !Task.isCancelled, isCurrentAgentRelay(subscription) else { return }
            let after = agentRelayHistory[session]?.cursor
            do {
                guard RxAuthService.shared.user?.id == target.account,
                      let token = await RxAuthService.shared.accessToken(forceRefresh: forceRefreshToken),
                      RxAuthService.shared.user?.id == target.account else {
                    throw URLError(.userAuthenticationRequired)
                }
                forceRefreshToken = false
                guard !Task.isCancelled, isCurrentAgentRelay(subscription), client === transport,
                      UIApplication.shared.applicationState == .active else { continue }
                let page = try await transport.readAgentMessages(fromHex: target.peer, scope: session, after: after, token: token)
                guard !Task.isCancelled, client === transport,
                      RxAuthService.shared.user?.id == target.account,
                      UIApplication.shared.applicationState == .active,
                      applyAgentRelayPage(page, to: subscription) else { continue }

                didForceRefreshToken = false
                requestedFallback = false
                if page.entries.isEmpty {
                    try await Task.sleep(for: .seconds(hasActiveAgentRelayReplay ? 2 : 8))
                }
            } catch {
                guard !Task.isCancelled, isCurrentAgentRelay(subscription) else { return }
                agentRelaySubscription?.readable = false
                if let relayError = error as? AgentRelayError, case .http(401) = relayError, !didForceRefreshToken {
                    didForceRefreshToken = true
                    forceRefreshToken = true
                    continue
                }
                if !requestedFallback, clock.now >= nextSnapshotAttempt,
                   await requestAgentRelayBaseline(for: subscription) {
                    requestedFallback = true
                    nextSnapshotAttempt = clock.now.advanced(by: .seconds(30))
                }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// A timed retry covers the case where the phone's relay socket stays
    /// connected while the paired Mac is temporarily offline.
    private func requestAgentRelayBaseline(for subscription: MobileAgentRelaySubscription) async -> Bool {
        guard !Task.isCancelled, isCurrentAgentRelay(subscription),
              pendingThreadMessageRequest?.sessionID != subscription.target.session else { return false }
        switch activeConnectionRoute {
        case .connecting, .offline:
            return false
        case .relay, .lan, .directInternet:
            await subscribe(to: subscription.target.session, automaticallyLoadHistory: true)
            return true
        }
    }

    /// Commit the cursor and materialized history together. A process exit before
    /// this write replays the previous page; message IDs and revisions make it safe.
    @discardableResult
    func applyAgentRelayPage(_ page: AgentRelayPage, to subscription: MobileAgentRelaySubscription) -> Bool {
        guard isCurrentAgentRelay(subscription) else { return false }
        let session = subscription.target.session
        let existing = messagesBySession[session] ?? []
        var messages = existing
        var history = agentRelayHistory[session] ?? MobileAgentRelayHistory()
        let previous = history
        history.select(subscription.target)
        let shouldSettleStreaming = history.apply(page, session: session, messages: &messages)
        agentRelaySubscription?.readable = true
        agentRelayHistory[session] = history
        if shouldSettleStreaming {
            updateSessionStreamingFlag(sessionID: session, isStreaming: false)
            setSessionThinking(sessionID: session, isThinking: false)
        }
        if messages != existing {
            messagesBySession[session] = messages
            finishLoadingThreadMessages(for: session)
        }
        if messages != existing || history != previous { saveThreadHistory(session: session) }
        return true
    }
}
