import CryptoKit
import Foundation
import OSLog
import RxCodeCore
import RxCodeSync

/// A displayed transcript can span a gap when the Mac has produced more than
/// one page since the last visit. Page from the start of the fresh suffix.
nonisolated struct MobileAgentHistory: Codable, Sendable {
    var messages: [ChatMessage] = []
    var nextPageBefore: UUID?

    mutating func apply(_ page: [ChatMessage], hasMore: Bool, before anchor: UUID? = nil) {
        let end: Int
        if let anchor {
            guard nextPageBefore == anchor, let index = messages.firstIndex(where: { $0.id == anchor }) else { return }
            end = index
        } else {
            end = messages.endIndex
        }
        guard let first = page.first else {
            if anchor != nil || messages.isEmpty { nextPageBefore = nil }
            return
        }
        let previous = messages[..<end]
        let ids = Set(page.map(\.id))
        let overlap = previous.firstIndex { ids.contains($0.id) }
        let prefix = hasMore ? previous[..<(overlap ?? end)] : previous[..<0]
        // A refreshed tail can reuse the part of history already synchronized.
        // A disjoint tail stays visible alongside the cache while we fill the gap.
        if !hasMore {
            nextPageBefore = nil
        } else if overlap.map({ previous[$0].id }) != first.id
                    || (nextPageBefore != nil && !prefix.contains { $0.id == nextPageBefore }) {
            nextPageBefore = first.id
        }
        // A snapshot captured before a live receipt can arrive after it.
        let receipts = Dictionary(previous.lazy.filter { $0.agentHasRead == true }.map { ($0.id, $0.agentReadAt) },
                                  uniquingKeysWith: { first, next in first ?? next })
        let refreshed = page.map { message in
            var message = message
            if let cachedReadAt = receipts[message.id] {
                message.agentHasRead = true
                message.agentReadAt = cachedReadAt ?? message.agentReadAt
            }
            return message
        }
        messages = prefix + refreshed + messages[end...]
    }
}

/// Serializes disk operations so a delayed write cannot undo a newer save or an unpair.
nonisolated final class MobileAgentHistoryCache: Sendable {
    private let io = DispatchQueue(label: "app.rxlab.rxcode.mobile.agent-history", qos: .utility)
    private let root: URL

    init(root: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AgentHistory", isDirectory: true)) {
        self.root = root
    }

    private func file(peer: String, session: String?) -> URL {
        let name = session.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() } ?? "hub"
        return root.appendingPathComponent(peer, isDirectory: true).appendingPathComponent(name + ".json")
    }

    func load<T: Decodable & Sendable>(_ type: T.Type, peer: String, session: String? = nil) async -> T? {
        await withCheckedContinuation { continuation in
            io.async {
                let value = (try? Data(contentsOf: self.file(peer: peer, session: session)))
                    .flatMap { try? JSONDecoder().decode(type, from: $0) }
                continuation.resume(returning: value)
            }
        }
    }

    func save<T: Encodable & Sendable>(_ value: T, peer: String, session: String? = nil) {
        io.async {
            let url = self.file(peer: peer, session: session)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtection])
            } catch {
                Logger(subsystem: "com.idealapp.RxCodeMobile", category: "AgentHistory")
                    .error("Could not save agent history: \(error.localizedDescription)")
            }
        }
    }

    func remove(peer: String, session: String) {
        io.async { try? FileManager.default.removeItem(at: self.file(peer: peer, session: session)) }
    }

    func prune(keeping peers: Set<String>) {
        io.async {
            let directories = (try? FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil)) ?? []
            for directory in directories where !peers.contains(directory.lastPathComponent) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }
}

extension MobileAppState {
    func restoreAgentHub(for peer: String) {
        guard !peer.isEmpty else { return }
        Task {
            guard var saved = await agentHistoryCache.load(AgentHubSnapshot.self, peer: peer),
                  pairedDesktopPubkey == peer, !receivedLiveAgentHub else { return }
            for index in saved.agents.indices {
                saved.agents[index].isStreaming = false
                saved.agents[index].isUsingComputer = false
            }
            agentHub = saved
        }
    }

    func restoreAgentHistory(session: String, peer: String) async {
        guard !restoredAgentSessions.contains(session) else { return }
        let saved = await agentHistoryCache.load(MobileAgentHistory.self, peer: peer, session: session)
        guard !Task.isCancelled, pairedDesktopPubkey == peer, activeSessionID == session,
              restoredAgentSessions.insert(session).inserted else { return }
        var history = saved ?? MobileAgentHistory()
        // Live events received during the read take precedence. Subscribing
        // next will establish which part of the transcript is complete.
        if let live = messagesBySession[session], !live.isEmpty {
            history.apply(live, hasMore: true)
        }
        if saved != nil || messagesBySession[session] != nil {
            messagesBySession[session] = history.messages
            agentHistoryAnchors[session] = history.nextPageBefore
        }
    }

    func applyAgentHistoryPage(_ messages: [ChatMessage], hasMore: Bool, session: String, before anchor: UUID? = nil) {
        var history = MobileAgentHistory(messages: messagesBySession[session] ?? [], nextPageBefore: agentHistoryAnchors[session])
        history.apply(messages, hasMore: hasMore, before: anchor)
        if messagesBySession[session] != history.messages {
            messagesBySession[session] = history.messages
            scheduleAgentHistorySave(session: session)
        }
        if agentHistoryAnchors[session] != history.nextPageBefore {
            agentHistoryAnchors[session] = history.nextPageBefore
            scheduleAgentHistorySave(session: session)
        }
        if history.nextPageBefore != nil {
            sessionsWithMoreMessages.insert(session)
            if activeSessionID == session {
                Task { if activeSessionID == session { await loadMoreMessages(sessionID: session) } }
            }
        } else {
            sessionsWithMoreMessages.remove(session)
        }
    }

    func scheduleAgentHistorySave(session: String) {
        guard restoredAgentSessions.contains(session) else { return }
        dirtyAgentSessions.insert(session)
        guard agentHistorySaveTask == nil else { return }
        agentHistorySaveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            flushAgentHistorySaves()
        }
    }

    func flushAgentHistorySaves() {
        agentHistorySaveTask?.cancel()
        agentHistorySaveTask = nil
        for session in dirtyAgentSessions {
            guard !pairedDesktopPubkey.isEmpty, let messages = messagesBySession[session] else { continue }
            let history = MobileAgentHistory(messages: messages, nextPageBefore: agentHistoryAnchors[session])
            agentHistoryCache.save(history, peer: pairedDesktopPubkey, session: session)
        }
        dirtyAgentSessions.removeAll()
    }
}
