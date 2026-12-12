import Foundation

public extension CloudAgentClient {
    /// Opens a subscription for one conversation. Cancel its consuming task when the
    /// conversation or account changes to close the socket and any in-flight catch-up.
    func events(conversationId: String, afterSeq: Int = 0) -> AsyncStream<CloudConversationEvent> {
        AsyncStream { continuation in
            let task = Task {
                await runEvents(conversationId: conversationId, afterSeq: afterSeq, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

struct CloudTurnActivity: Decodable, Sendable {
    let kind: String?
    let status: String?
    let createdAt: String?
    let detail: JSONValue?

    var readReceipt: CloudAgentReadReceipt? {
        guard kind == "agent_turn", status == "pending", let createdAt,
              detail?["triggerKind"]?.stringValue == "message",
              let id = detail?["triggerId"]?.stringValue else { return nil }
        let seq = detail?["triggerSeq"]?.numberValue.flatMap { Int(exactly: $0) }
        return CloudAgentReadReceipt(messageId: id, seq: seq, readAt: createdAt)
    }
}

private extension CloudAgentClient {
    typealias Events = AsyncStream<CloudConversationEvent>.Continuation

    struct SocketTicket: Decodable {
        let ticket: String
        let wsPath: String
    }
}

extension CloudAgentClient {
    struct SocketFrame: Decodable, Sendable {
        let type: String
        let conversationId: String?
        let seq: Int?
        let message: CloudMessage?
        let messageId: String?
        let clearedUpToSeq: Int?
        let activity: CloudTurnActivity?
        let agentId: JSONValue?
        let pose: JSONValue?
        let updatedAt: JSONValue?
        let expiresAt: JSONValue?
        let code: Int?
        let error: String?
    }
}

/// A reconnect replays the current poses. Keep these updates separate from
/// message sequencing, read receipts, and the persisted transcript.
struct CloudConversationPoses {
    let conversationId: String
    private var latest: [String: Date] = [:]
    private var poses: [String: String] = [:]
    private var expirations: [String: Date] = [:]

    var nextExpiry: Date? { expirations.values.min() }

    init(conversationId: String) { self.conversationId = conversationId }

    mutating func receive(_ frame: CloudAgentClient.SocketFrame, now: Date = .now) -> CloudConversationEvent? {
        guard frame.type == "agent_pose", frame.conversationId == conversationId,
              let agent = frame.agentId?.stringValue, !agent.isEmpty,
              let pose = frame.pose?.stringValue,
              AvatarDesign.presets.contains(pose) || pose.wholeMatch(of: /custom-[a-z0-9][a-z0-9-]{0,31}/) != nil,
              let stamp = frame.updatedAt?.stringValue,
              let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
                ?? (try? Date.ISO8601FormatStyle().parse(stamp)),
              date > now.addingTimeInterval(-90), date > (latest[agent] ?? .distantPast) else { return nil }
        latest[agent] = date
        let deadline = frame.expiresAt?.stringValue.flatMap { stamp in
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
                ?? (try? Date.ISO8601FormatStyle().parse(stamp))
        }
        expirations[agent] = min(deadline ?? .distantFuture, date.addingTimeInterval(90))
        if let deadline, deadline <= now { return expire(now: now) }
        guard poses.updateValue(pose, forKey: agent) != pose else { return nil }
        return .agentPoses(poses)
    }

    // Flowcy refreshes a running pose every 30s. Expire abandoned turns after 90s.
    mutating func expire(now: Date = .now) -> CloudConversationEvent? {
        let cutoff = now.addingTimeInterval(-90)
        latest = latest.filter { $0.value > cutoff }
        var changed = false
        for (agent, expiry) in expirations where expiry <= now {
            expirations.removeValue(forKey: agent)
            if poses.removeValue(forKey: agent) != nil { changed = true }
        }
        return changed ? .agentPoses(poses) : nil
    }
}

private extension CloudAgentClient {
    struct CatchUpResult: Sendable {
        let messages: [CloudMessage]
        let deletedMessageIds: [String]
        let isTyping: Bool?
        let latestRead: CloudAgentReadReceipt?
    }

    enum SocketInput: Sendable {
        case frame(SocketFrame)
        case history(CatchUpResult)
        case poseExpiry(Date)
        case heartbeat
    }

    func runEvents(conversationId: String, afterSeq: Int, continuation: Events) async {
        var reconciler = CloudConversationReconciler(lastReceivedSeq: afterSeq)
        var retryDelay = 1
        while !Task.isCancelled {
            // History is available as soon as REST responds, even when the
            // realtime service is offline or its ticket endpoint is missing.
            reconciler.beginHistory()
            do {
                let history = try await catchUp(conversationId: conversationId, afterSeq: reconciler.lastReceivedSeq)
                try Task.checkCancellation()
                applyHistory(history, reconciler: &reconciler, continuation: continuation)
            } catch {
                guard !Task.isCancelled else { return }
                if (error as? CloudAgentClientError)?.membershipLost == true {
                    continuation.yield(.revoked)
                    return
                }
                continuation.yield(.reconnecting(error.localizedDescription))
                if (error as? CloudAgentClientError) == .signInRequired { return }
            }

            var openedSocket = false
            do {
                let socket = try await openSocket()
                openedSocket = true
                try await observeSocket(
                    socket,
                    conversationId: conversationId,
                    reconciler: &reconciler,
                    continuation: continuation,
                    retryDelay: &retryDelay
                )
            } catch {
                guard !Task.isCancelled else { return }
                // A ticket error is service-wide. Only a conversation HTTP
                // response or an error after subscribing can revoke membership.
                if openedSocket, (error as? CloudAgentClientError)?.membershipLost == true {
                    continuation.yield(.revoked)
                    return
                }
                continuation.yield(.reconnecting(error.localizedDescription))
                if (error as? CloudAgentClientError) == .signInRequired { return }
            }

            do {
                try await Task.sleep(for: .seconds(retryDelay))
                retryDelay = min(retryDelay * 2, 20)
            } catch {
                return
            }
        }
    }

    func applyHistory(
        _ history: CatchUpResult,
        reconciler: inout CloudConversationReconciler,
        continuation: Events
    ) {
        if let receipt = history.latestRead, let event = reconciler.receiveRead(receipt) {
            continuation.yield(event)
        }
        let messages = reconciler.finishHistory(history.messages)
        emit(messages, reconciler: reconciler, continuation: continuation)
        if !history.deletedMessageIds.isEmpty {
            continuation.yield(.messagesDeleted(history.deletedMessageIds))
        }
        if let isTyping = history.isTyping {
            continuation.yield(.typing(isTyping))
        }
    }

    func openSocket() async throws -> URLSessionWebSocketTask {
        let ticket = try await request(["ws-ticket"], method: "POST", body: [:], as: SocketTicket.self)
        guard ticket.wsPath.hasPrefix("/"), !ticket.wsPath.hasPrefix("//"),
              var components = URLComponents(url: webSocketBaseURL, resolvingAgainstBaseURL: false) else {
            throw CloudAgentClientError.invalidResponse
        }
        switch components.scheme {
        case "https", "wss": components.scheme = "wss"
        case "http", "ws": components.scheme = "ws"
        default: throw CloudAgentClientError.invalidResponse
        }
        components.path = ticket.wsPath
        components.queryItems = [URLQueryItem(name: "ticket", value: ticket.ticket)]
        components.fragment = nil
        guard let url = components.url else { throw CloudAgentClientError.invalidResponse }
        return session.webSocketTask(with: url)
    }

    func observeSocket(
        _ socket: URLSessionWebSocketTask,
        conversationId: String,
        reconciler: inout CloudConversationReconciler,
        continuation: Events,
        retryDelay: inout Int
    ) async throws {
        try await withTaskCancellationHandler {
            socket.resume()
            defer { socket.cancel(with: .goingAway, reason: nil) }
            let subscribe = try JSONEncoder().encode(["type": "subscribe", "conversationId": conversationId])
            try await socket.send(.string(String(decoding: subscribe, as: UTF8.self)))
            reconciler.beginHistory()

            try await withThrowingTaskGroup(of: SocketInput.self) { group in
                // Closing the socket unblocks its pending receive when catch-up or heartbeat fails.
                defer {
                    socket.cancel(with: .goingAway, reason: nil)
                    group.cancelAll()
                }

                var poses = CloudConversationPoses(conversationId: conversationId)
                var scheduledExpiry: Date?
                var subscribed = false
                var announcedConnected = false
                var waitingForPong = false
                group.addTask { try await Self.receiveFrame(socket) }
                group.addTask { try await Self.heartbeat() }

                while let input = try await group.next() {
                    try Task.checkCancellation()
                    switch input {
                    case .frame(let frame):
                        if let id = frame.conversationId, id != conversationId {
                            group.addTask { try await Self.receiveFrame(socket) }
                            continue
                        }
                        switch frame.type {
                        case "subscribed":
                            guard frame.conversationId == conversationId else { break }
                            if !subscribed {
                                subscribed = true
                                let cursor = reconciler.lastReceivedSeq
                                group.addTask { .history(try await catchUp(conversationId: conversationId, afterSeq: cursor)) }
                            }
                        case "message":
                            guard let message = frame.message, message.conversationId == conversationId,
                                  frame.seq == message.seq else { break }
                            let messages = reconciler.receive(message)
                            emit(messages, reconciler: reconciler, continuation: continuation)
                            if reconciler.hasGap && !reconciler.isLoadingHistory {
                                reconciler.beginHistory()
                                let cursor = reconciler.lastReceivedSeq
                                group.addTask { .history(try await catchUp(conversationId: conversationId, afterSeq: cursor)) }
                            }
                        case "message_deleted":
                            if let messageId = frame.messageId {
                                continuation.yield(.messagesDeleted([messageId]))
                            }
                        case "conversation_cleared":
                            if let upTo = frame.clearedUpToSeq {
                                poses = CloudConversationPoses(conversationId: conversationId)
                                continuation.yield(.cleared(upToSeq: upTo))
                            }
                        case "agent_pose":
                            if let event = poses.receive(frame) {
                                continuation.yield(event)
                            }
                        case "activity":
                            if frame.conversationId == conversationId, let receipt = frame.activity?.readReceipt,
                               let event = reconciler.receiveRead(receipt) {
                                continuation.yield(event)
                            }
                            if frame.activity?.kind == "agent_turn", let status = frame.activity?.status {
                                continuation.yield(.typing(status == "pending"))
                            }
                        case "conversation_stopped":
                            if frame.conversationId == conversationId {
                                continuation.yield(.typing(false))
                                poses = CloudConversationPoses(conversationId: conversationId)
                                continuation.yield(.stopped)
                            }
                        case "revoked":
                            throw CloudAgentClientError.requestFailed(status: 403, message: "Conversation access was revoked.")
                        case "error":
                            throw CloudAgentClientError.requestFailed(
                                status: frame.code ?? 500,
                                message: frame.error ?? "The conversation subscription failed."
                            )
                        case "pong":
                            waitingForPong = false
                        default:
                            break
                        }
                        group.addTask { try await Self.receiveFrame(socket) }
                    case .history(let history):
                        applyHistory(history, reconciler: &reconciler, continuation: continuation)
                        if !announcedConnected {
                            announcedConnected = true
                            retryDelay = 1
                            continuation.yield(.connected)
                        }
                    case .poseExpiry(let expiry):
                        if scheduledExpiry == expiry { scheduledExpiry = nil }
                        if let event = poses.expire() { continuation.yield(event) }
                    case .heartbeat:
                        if let event = poses.expire() { continuation.yield(event) }
                        guard subscribed, !waitingForPong else { throw URLError(.timedOut) }
                        try await socket.send(.string(#"{"type":"ping"}"#))
                        waitingForPong = true
                        group.addTask { try await Self.heartbeat() }
                        if !reconciler.isLoadingHistory {
                            reconciler.beginHistory()
                            let cursor = reconciler.lastReceivedSeq
                            group.addTask { .history(try await catchUp(conversationId: conversationId, afterSeq: cursor)) }
                        }
                    }
                    if let expiry = poses.nextExpiry, expiry < (scheduledExpiry ?? .distantFuture) {
                        scheduledExpiry = expiry
                        group.addTask {
                            try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                            return .poseExpiry(expiry)
                        }
                    }
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    static func receiveFrame(_ socket: URLSessionWebSocketTask) async throws -> SocketInput {
        let data: Data
        switch try await socket.receive() {
        case .data(let bytes): data = bytes
        case .string(let text): data = Data(text.utf8)
        @unknown default: throw CloudAgentClientError.invalidResponse
        }
        return .frame(try JSONDecoder().decode(SocketFrame.self, from: data))
    }

    static func heartbeat() async throws -> SocketInput {
        try await Task.sleep(for: .seconds(15))
        return .heartbeat
    }

    func catchUp(conversationId: String, afterSeq: Int) async throws -> CatchUpResult {
        let limit = 100
        var messages: [CloudMessage] = []
        var deletedMessageIds: [String] = []
        var isTyping: Bool?
        var latestRead: CloudAgentReadReceipt?
        var pageCursor = afterSeq
        var target: Int?
        var firstPage = true
        while true {
            let page = try await messagePage(
                conversationId: conversationId,
                afterSeq: pageCursor,
                limit: limit,
                includeReplyState: firstPage
            )
            if firstPage {
                firstPage = false
                if let deleted = page.deletedMessageIds { deletedMessageIds = deleted }
                if let replyState = page.replyState {
                    isTyping = replyState.isActive
                    latestRead = replyState.latestRead
                }
            }
            if target == nil { target = page.lastSeq }
            let current = page.messages.filter { $0.conversationId == conversationId }
            messages.append(contentsOf: current)
            guard page.messages.count == limit,
                  let end = current.map(\.seq).max(),
                  end > pageCursor,
                  target.map({ end < $0 }) ?? true else {
                return CatchUpResult(messages: messages, deletedMessageIds: deletedMessageIds, isTyping: isTyping, latestRead: latestRead)
            }
            // This is only a page cursor. The subscription checkpoint advances in the reconciler.
            pageCursor = end
        }
    }

    func emit(_ messages: [CloudMessage], reconciler: CloudConversationReconciler, continuation: Events) {
        guard !messages.isEmpty else { return }
        continuation.yield(.messages(messages, lastReceivedSeq: reconciler.lastReceivedSeq))
    }
}

public extension CloudAgentClient {
    /// Socket notifications and reconnects wake the same ordered catch-up.
    /// Only a complete, authorized response advances the local checkpoint.
    func groupSnapshots() -> AsyncStream<[ProjectGroup]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { output in
            let task = Task {
                let (wakeups, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let timer = Task {
                    while !Task.isCancelled {
                        signal.yield()
                        try? await Task.sleep(for: .seconds(10))
                    }
                }
                var subscription: Task<Void, Never>?
                var subscribed = Set<UUID>()
                var cache: [UUID: ProjectGroup] = [:]
                defer {
                    timer.cancel()
                    subscription?.cancel()
                    signal.finish()
                    output.finish()
                }
                for await _ in wakeups {
                    guard !Task.isCancelled else { return }
                    do {
                        cache = try await projectUpdates(cache)
                        let snapshot = cache.values.sorted { $0.id.uuidString < $1.id.uuidString }
                        try Task.checkCancellation()
                        output.yield(snapshot)
                        let ids = Set(snapshot.map(\.id))
                        guard subscribed != ids else { continue }
                        subscribed = ids
                        subscription?.cancel()
                        subscription = Task {
                            guard !ids.isEmpty else { return }
                            while !Task.isCancelled {
                                do {
                                    let socket = try await openSocket()
                                    try await withTaskCancellationHandler {
                                        socket.resume()
                                        defer { socket.cancel(with: .goingAway, reason: nil) }
                                        for id in ids {
                                            let data = try JSONEncoder().encode(["type": "subscribe", "conversationId": id.uuidString])
                                            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
                                        }
                                        while !Task.isCancelled {
                                            if case .frame(let frame) = try await Self.receiveFrame(socket),
                                               ["subscribed", "project_revision", "revoked", "error"].contains(frame.type) {
                                                signal.yield()
                                            }
                                        }
                                    } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
                                } catch {
                                    try? await Task.sleep(for: .seconds(10))
                                }
                            }
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        // Retain the checkpoint across transport loss, never across revocation.
                        if !(error is URLError) { cache.removeAll() }
                        output.yield([])
                        subscription?.cancel()
                        subscribed.removeAll()
                    }
                }
            }
            output.onTermination = { _ in task.cancel() }
        }
    }
}
