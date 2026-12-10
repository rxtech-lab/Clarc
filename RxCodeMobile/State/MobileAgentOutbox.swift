import Combine
import Foundation
import Observation
import RxCodeCore
import RxCodeSync

/// Text messages to agents that the Mac has not confirmed yet.
///
/// A message is listed here from the moment the user sends it, with or without
/// a connection, and stays until the Mac confirms it. Each agent's messages go
/// out one at a time, in order. They are saved, so closing the app keeps them.
@MainActor @Observable
final class MobileAgentOutbox {
    nonisolated struct Message: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        let peer: String
        let agentID: UUID
        /// What the agent receives, including any reply markup.
        let text: String
        var sentAt = Date()
        /// Why the message needs the user to send it again.
        var failure: String?
        /// It may have reached the Mac without the confirmation coming back.
        var isUnconfirmed = false
        /// Projects explicitly referenced by `@` mention, preserved through retries.
        var referencedProjectIDs: [UUID]? = nil
        var referencedCloudProjectIDs: [String]? = nil
    }

    /// The outbox's view of the paired Mac.
    struct Transport {
        var peer: () -> String
        var waitUntilConnected: () async -> Void
        /// Whether the Mac recognizes a message sent twice. `nil` until known.
        var recognizesRepeats: () -> Bool?
        /// Returns once the Mac has the message.
        var send: (Message) async throws -> AgentResultPayload
        var onDelivered: (Message, AgentResultPayload) -> Void
        var onFailed: () -> Void = {}
        var retryDelay: Duration = .seconds(2)
    }

    private(set) var messages: [Message] = []
    /// The conversation each agent's latest delivered message went to.
    private(set) var conversations: [UUID: String] = [:]

    @ObservationIgnored private let transport: Transport
    @ObservationIgnored private let store: MobileAgentHistoryCache
    @ObservationIgnored private var workers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var restoredPeers: Set<String> = []

    /// Unsent messages exist nowhere else, so they don't belong in Caches.
    static let defaultStore = MobileAgentHistoryCache(
        root: URL.applicationSupportDirectory.appendingPathComponent("AgentOutbox", isDirectory: true)
    )

    init(transport: Transport, store: MobileAgentHistoryCache = MobileAgentOutbox.defaultStore) {
        self.transport = transport
        self.store = store
    }

    func messages(for agentID: UUID) -> [Message] {
        let peer = transport.peer()
        return messages.filter { $0.agentID == agentID && $0.peer == peer }
    }

    func send(
        _ text: String, to agentID: UUID,
        referencedProjectIDs: [UUID] = [], referencedCloudProjectIDs: [String] = []
    ) {
        let peer = transport.peer()
        guard !peer.isEmpty else { return }
        messages.append(Message(
            peer: peer,
            agentID: agentID,
            text: text,
            referencedProjectIDs: referencedProjectIDs.isEmpty ? nil : referencedProjectIDs,
            referencedCloudProjectIDs: referencedCloudProjectIDs.isEmpty ? nil : referencedCloudProjectIDs
        ))
        save(peer)
        deliver(agentID)
    }

    /// Sends a failed message again, after everything already waiting.
    func retry(_ id: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == id && $0.failure != nil }) else { return }
        var message = messages.remove(at: index)
        message.failure = nil
        message.isUnconfirmed = false
        message.sentAt = .now
        messages.append(message)
        save(message.peer)
        deliver(message.agentID)
    }

    func remove(_ id: UUID) {
        guard let message = messages.first(where: { $0.id == id }) else { return }
        messages.removeAll { $0.id == id }
        save(message.peer)
    }

    /// Drops everything for an agent whose conversation the user cleared.
    func removeAll(for agentID: UUID) {
        let peers = Set(messages.filter { $0.agentID == agentID }.map(\.peer))
        messages.removeAll { $0.agentID == agentID }
        conversations[agentID] = nil
        peers.forEach(save)
    }

    /// Forgets Macs that are no longer paired.
    func prune(keeping peers: Set<String>) {
        messages.removeAll { !peers.contains($0.peer) }
        store.prune(keeping: peers)
    }

    /// Loads what was left unsent to the active Mac and continues sending it.
    func resume() async {
        let peer = transport.peer()
        guard !peer.isEmpty else { return }
        if restoredPeers.insert(peer).inserted, let saved = await store.load([Message].self, peer: peer) {
            let known = Set(messages.map(\.id))
            let restored = saved.filter { !known.contains($0.id) }
            if !restored.isEmpty {
                messages = restored + messages
                save(peer)
            }
        }
        for agentID in Set(messages.map(\.agentID)) { deliver(agentID) }
    }

    private func next(for agentID: UUID) -> Message? {
        messages(for: agentID).first { $0.failure == nil }
    }

    private func deliver(_ agentID: UUID) {
        guard workers[agentID] == nil else { return }
        workers[agentID] = Task {
            while next(for: agentID) != nil {
                await transport.waitUntilConnected()
                // Read again: the wait may have outlasted the message or the Mac.
                guard let message = next(for: agentID) else { break }
                await attempt(message)
            }
            workers[agentID] = nil
        }
    }

    private func attempt(_ message: Message) async {
        if message.isUnconfirmed {
            switch transport.recognizesRepeats() {
            case true?: break
            case false?:
                // An older Mac would pass a repeated message to the agent twice.
                return fail(message.id, reason: MobileAgentRequestError.timedOut.localizedDescription)
            case nil:
                try? await Task.sleep(for: transport.retryDelay)
                return
            }
        }
        update(message.id) { $0.isUnconfirmed = true }
        do {
            let result = try await transport.send(message)
            guard messages.contains(where: { $0.id == message.id }) else { return }
            if let session = result.sessionID { conversations[message.agentID] = session }
            // Into the transcript first, so the message is never missing from both.
            transport.onDelivered(message, result)
            remove(message.id)
        } catch MobileAgentRequestError.failed(let reason) {
            fail(message.id, reason: MobileAgentRequestError.failed(reason).localizedDescription)
        } catch MobileAgentRequestError.timedOut {
            // Still sending. The next attempt follows right away.
        } catch {
            // Nothing left the phone this time.
            update(message.id) { $0.isUnconfirmed = message.isUnconfirmed }
            try? await Task.sleep(for: transport.retryDelay)
        }
    }

    private func fail(_ id: UUID, reason: String) {
        guard messages.contains(where: { $0.id == id }) else { return }
        update(id) { $0.failure = reason }
        transport.onFailed()
    }

    private func update(_ id: UUID, _ change: (inout Message) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        var message = messages[index]
        change(&message)
        guard message != messages[index] else { return }
        messages[index] = message
        save(message.peer)
    }

    private func save(_ peer: String) {
        store.save(messages.filter { $0.peer == peer }, peer: peer)
    }
}

extension MobileAppState {
    func makeAgentOutbox() -> MobileAgentOutbox {
        MobileAgentOutbox(transport: .init(
            peer: { [weak self] in self?.pairedDesktopPubkey ?? "" },
            waitUntilConnected: { [weak self] in
                guard let states = self?.$connectionState.values else { return }
                for await state in states where state == .connected { return }
            },
            recognizesRepeats: { [weak self] in
                guard let self else { return nil }
                if agentHub.recognizesRepeatedMessages == true { return true }
                return receivedLiveAgentHub ? false : nil
            },
            send: { [weak self] message in
                guard let self else { throw CancellationError() }
                // A retry keeps its ID, so the previous refusal would answer it.
                if latestAgentResult?.clientRequestID == message.id, latestAgentResult?.ok == false { latestAgentResult = nil }
                let repeats = agentHub.recognizesRepeatedMessages == true
                return try await performAgentRequest(
                    .init(
                        clientRequestID: message.id,
                        operation: .sendMessage,
                        agentID: message.agentID,
                        text: message.text,
                        referencedProjectIDs: message.referencedProjectIDs,
                        referencedCloudProjectIDs: message.referencedCloudProjectIDs
                    ),
                    timeout: .seconds(repeats ? 10 : 30)
                )
            },
            onDelivered: { [weak self] message, result in
                // An older Mac gives its copy another ID and sends that itself.
                guard let self, let session = result.sessionID, result.messageID == message.id else { return }
                var delivered = ChatMessage(
                    id: message.id, role: .user, content: message.text, timestamp: message.sentAt,
                    referencedProjectIDs: message.referencedProjectIDs
                )
                delivered.agentHasRead = false
                applySessionUpdate(.init(sessionID: resolveSessionID(session), kind: .messageAppended, message: delivered))
            },
            onFailed: { MobileHaptics.connectionError() }
        ))
    }
}
