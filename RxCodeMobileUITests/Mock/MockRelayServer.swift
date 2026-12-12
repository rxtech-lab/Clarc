import CryptoKit
import Foundation
import Network
import RxCodeCore
import RxCodeSync

/// An in-process WebSocket server that stands in for both the relay router and
/// the paired desktop peer during UI tests.
///
/// It listens on an ephemeral `localhost` port, accepts the app's WebSocket
/// connection, decrypts the envelopes the app sends using `RxCodeSync`'s own
/// crypto, and replies with canned `snapshot` payloads built from `MockFixtures`.
/// The app is paired against this server's deterministic desktop identity by the
/// UI-test launch arguments, so no real QR-code pairing handshake happens.
///
/// The wire framing mirrors `RelayClient` exactly: a plain `JSONEncoder` (default
/// `.deferredToDate`), `SessionCrypto.seal`/`open` with no extra salt, and the
/// sealed `Envelope` sent as a binary WebSocket message.
nonisolated final class MockRelayServer: @unchecked Sendable {

    enum MockError: Error {
        case startTimedOut
        case noPort
    }

    /// Deterministic 32-byte Curve25519 private key. The matching public-key hex
    /// is handed to the app via launch arguments so it pairs against exactly
    /// this identity. Any fixed 32 bytes form a valid X25519 scalar.
    private static let desktopPrivateKeyBytes = [UInt8](repeating: 0x42, count: 32)

    /// The desktop identity the mock impersonates.
    let desktopIdentity: DeviceIdentity
    var desktopPublicKeyHex: String { desktopIdentity.publicKeyHex }

    private let settings: MobileSettingsSnapshot?
    private var baseFixtures: MockFixtures
    private let queue = DispatchQueue(label: "com.idealapp.RxCodeMobile.MockRelayServer")

    private var listener: NWListener?
    private var connection: NWConnection?
    /// Learned from the first decrypted envelope's `from` field.
    private var mobilePublicKey: Curve25519.KeyAgreement.PublicKey?

    // MARK: - Dynamic state
    //
    // Sessions/threads that the test created at runtime by sending a
    // `newSessionRequest`. The mock server treats those exactly like persisted
    // fixture rows — they ride along in every snapshot from then on so the
    // mobile app sees a stable thread on subsequent refreshes/subscribes,
    // letting tests assert the chat view stays populated after creation.
    private var dynamicSessions: [SessionSummary] = []
    private var dynamicThreadSummaries: [MobileThreadSummary] = []
    private var dynamicMessagesBySession: [String: [ChatMessage]] = [:]
    private var newSessionRequest: NewSessionRequestPayload?
    var latestNewSessionRequest: NewSessionRequestPayload? { queue.sync { newSessionRequest } }
    private var uploadListeners: [NWListener] = []
    private var uploadedFiles: [String: Data] = [:]
    private var receivedPhotos: [Data] = []
    var newThreadPhotos: [Data] { queue.sync { receivedPhotos } }
    private var userMessages: [UserMessagePayload] = []
    var receivedUserMessages: [UserMessagePayload] { queue.sync { userMessages } }
    /// Off to leave messages to agents unconfirmed, like a Mac that is asleep.
    private var confirmsAgentMessages = true
    private var callControls: [VoiceCallControl] = []
    var receivedCallControls: [VoiceCallControl] { queue.sync { callControls } }
    /// Set before `start()` to end every dialed call with this reason.
    var callRejection: VoiceCallEndReason?
    private var debateHost: AgentModel?
    private var debateReviewers: [DebateReviewer] = []
    private var debateMessages: [DebateMessage] = []
    private var debateVersion: DebatePlanVersion?
    private var debateImplementations: [String] = []
    private var newSessionCounter = 0
    private var confirmationDecisions: [String: ConfirmationDecisionPayload] = [:]
    private var screenRequests: [ScreenShareRequestPayload] = []
    private var screenInputs: [RemoteInputPayload] = []
    private var screenFrameAcks: [ScreenFrameAckPayload] = []

    var receivedScreenRequests: [ScreenShareRequestPayload] { queue.sync { screenRequests } }
    var receivedScreenInputs: [RemoteInputPayload] { queue.sync { screenInputs } }
    var receivedScreenFrameAcks: [ScreenFrameAckPayload] { queue.sync { screenFrameAcks } }

    func sendScreenState(_ state: ScreenShareStatePayload, frame: ScreenFramePayload? = nil) {
        queue.sync {
            guard let connection else { return }
            send(.screenShareState(state), on: connection)
            if let frame { send(.screenFrame(frame), on: connection) }
        }
    }

    func sendConfirmations(_ prompts: [PendingConfirmationPayload]) {
        queue.sync {
            guard let connection else { return }
            send(.confirmationQueue(.init(confirmations: prompts)), on: connection)
        }
    }

    func updateAgentHub(_ snapshot: AgentHubSnapshot) {
        queue.sync {
            baseFixtures.agentHub = snapshot
            if let connection { sendAgentHub(on: connection) }
        }
    }

    func setConfirmsAgentMessages(_ confirms: Bool) {
        queue.sync { confirmsAgentMessages = confirms }
    }

    func confirmationDecision(for id: String) -> Bool? {
        queue.sync { confirmationDecisions[id]?.confirmed }
    }

    func alwaysAllowed(for id: String) -> Bool {
        queue.sync { confirmationDecisions[id]?.always == true }
    }

    func sendMessageUpdate(_ message: ChatMessage, in sessionID: String, kind: SessionUpdatePayload.Kind = .messageUpdated) {
        queue.sync {
            guard let connection else { return }
            send(.sessionUpdate(.init(sessionID: sessionID, kind: kind, message: message)), on: connection)
        }
    }

    func setMessages(_ messages: [ChatMessage], for sessionID: String) {
        queue.sync { dynamicMessagesBySession[sessionID] = messages }
    }

    /// Ephemeral port the listener bound to. Valid after `start()` returns.
    private(set) var port: UInt16 = 0

    /// WebSocket URL the app should connect to. Valid only after `start()`.
    var relayURL: String { "ws://127.0.0.1:\(port)/ws" }

    init(fixtures: MockFixtures, settings: MobileSettingsSnapshot? = nil, desktopKeyByte: UInt8? = nil) {
        self.settings = settings
        self.baseFixtures = fixtures
        // Fixed 32 bytes — guaranteed a valid private key, so `try!` is safe.
        let key = try! Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: Data(desktopKeyByte.map { [UInt8](repeating: $0, count: 32) } ?? Self.desktopPrivateKeyBytes)
        )
        self.desktopIdentity = DeviceIdentity(privateKey: key)
    }

    // MARK: - Lifecycle

    /// Starts the listener and blocks until it is ready (or fails). Safe to call
    /// from the test's `setUp`.
    func start() throws {
        let wsOptions = NWProtocolWebSocket.Options()
        // Auto-answer the app's WebSocket pings — `RelayClient` only flips to
        // `.connected` once a ping round-trips, which is what makes the app send
        // its first `requestSnapshot`.
        wsOptions.autoReplyPing = true

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener

        let ready = DispatchSemaphore(value: 0)
        let failure = Locked<Error?>(nil)

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let error):
                failure.value = error
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)

        if ready.wait(timeout: .now() + 5) == .timedOut {
            listener.cancel()
            throw MockError.startTimedOut
        }
        if let error = failure.value {
            listener.cancel()
            throw error
        }
        guard let boundPort = listener.port?.rawValue else {
            listener.cancel()
            throw MockError.noPort
        }
        port = boundPort
    }

    /// Tears the server down. Safe to call from the test's `tearDown`.
    func stop() {
        queue.sync {
            connection?.cancel()
            connection = nil
            listener?.cancel()
            listener = nil
            uploadListeners.forEach { $0.cancel() }
            uploadListeners.removeAll()
        }
    }

    /// Serves synthetic, sealed photo bytes on loopback. The app still runs its
    /// production ciphertext size, decryption, and WebP validation.
    func serveEncryptedPhoto(_ ciphertext: Data) throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let download = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        download.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        download.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, error in
                guard error == nil else { connection.cancel(); return }
                let response = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(ciphertext.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8) + ciphertext,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        queue.sync { uploadListeners.append(download) }
        download.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw MockError.startTimedOut }
        guard let port = download.port else { throw MockError.noPort }
        return URL(string: "http://127.0.0.1:\(port)/agent-photo")!
    }

    // MARK: - Connection handling

    /// Each registration issues a one-use loopback PUT URL for encrypted file bytes.
    private func registerUpload(size: Int, requestID: UUID, relay: NWConnection) {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            let upload = try NWListener(using: parameters)
            uploadListeners.append(upload)
            let ticket = UUID().uuidString
            upload.newConnectionHandler = { [weak self] client in
                guard let self else { return }
                client.start(queue: self.queue)
                self.readUpload(on: client, ticket: ticket, expected: size + 28, received: Data())
            }
            upload.stateUpdateHandler = { [weak self, weak upload] state in
                guard let self else { return }
                var result = AgentResultPayload(clientRequestID: requestID, ok: true)
                switch state {
                case .ready:
                    guard let port = upload?.port else { return }
                    let json = """
                    {"ticket":"\(ticket)","upload":{"url":"http://127.0.0.1:\(port)/\(ticket)","headers":{}}}
                    """
                    result.registration = try? JSONDecoder().decode(AgentAttachmentTransfer.Registration.self, from: Data(json.utf8))
                case .failed(let error):
                    result = .init(clientRequestID: requestID, ok: false, error: error.localizedDescription)
                default:
                    return
                }
                self.send(.agentResult(result), on: relay)
            }
            upload.start(queue: queue)
        } catch {
            send(.agentResult(.init(clientRequestID: requestID, ok: false, error: error.localizedDescription)), on: relay)
        }
    }

    private func readUpload(on client: NWConnection, ticket: String, expected: Int, received: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self, let chunk, error == nil else { client.cancel(); return }
            var bytes = received
            bytes.append(chunk)
            if let separator = bytes.range(of: Data("\r\n\r\n".utf8)), bytes.count - separator.upperBound >= expected {
                let headers = String(decoding: bytes[..<separator.lowerBound], as: UTF8.self)
                let valid = headers.hasPrefix("PUT /\(ticket) HTTP/1.") && bytes.count - separator.upperBound == expected
                    && self.uploadedFiles[ticket] == nil
                if valid { self.uploadedFiles[ticket] = bytes.suffix(expected) }
                let response = "HTTP/1.1 \(valid ? "200 OK" : "400 Bad Request")\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                client.send(content: Data(response.utf8), completion: .contentProcessed { _ in client.cancel() })
            } else if !complete {
                self.readUpload(on: client, ticket: ticket, expected: expected, received: bytes)
            } else {
                client.cancel()
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: queue)
        receive(on: connection)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.handleIncoming(data, on: connection)
            }
            // Stop the loop once the peer closes (no data) or errors.
            if error == nil, data != nil {
                self.receive(on: connection)
            }
        }
    }

    /// Decrypt one inbound envelope and reply if it is a payload we mock.
    private func handleIncoming(_ raw: Data, on connection: NWConnection) {
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: raw),
              let nonce = envelope.nonceData,
              let ciphertext = envelope.ciphertextData,
              let fromRaw = Self.data(fromHex: envelope.from),
              let mobileKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: fromRaw)
        else { return }

        mobilePublicKey = mobileKey

        guard let plaintext = try? SessionCrypto.open(
            ciphertext: ciphertext,
            nonce: nonce,
            recipient: desktopIdentity.privateKey,
            sender: mobileKey
        ),
            let payload = try? decoder.decode(Payload.self, from: plaintext)
        else { return }

        switch payload {
        case .autopilotRequest(let request) where request.operation == AutopilotOp.debate.rawValue:
            guard let data = request.body,
                  let operation = try? decoder.decode(DebateRequest.self, from: data),
                  let reply = try? debateReply(operation) else { return }
            send(.autopilotResult(.init(clientRequestID: request.clientRequestID, domain: request.domain,
                                        operation: request.operation, ok: true, body: reply)), on: connection)
        case .voiceCall(let control):
            callControls.append(control)
            // Like a Mac, refuse a call whose title isn't the thread's title.
            if case .dial(let invite) = control,
               callRejection != nil || !baseFixtures.sessions.contains(where: { $0.title == invite.title }) {
                var ledger = VoiceCallLedger()
                _ = ledger.invite(invite)
                if let ended = ledger.finish(invite.id, reason: callRejection ?? .failed) {
                    send(.voiceCall(.state(ended)), on: connection)
                }
            }
        case .screenShareRequest(let request):
            screenRequests.append(request)
        case .screenFrameAck(let ack):
            screenFrameAcks.append(ack)
        case .remoteInput(let event):
            screenInputs.append(event)
        case .confirmationDecision(let decision):
            confirmationDecisions[decision.id] = decision
            send(.confirmationQueue(.init(confirmations: [])), on: connection)
        case .requestSnapshot(let request):
            sendAgentHub(on: connection)
            send(.snapshot(currentSnapshot(activeSessionID: request.activeSessionID)),
                 on: connection)
        case .agentRequest(let request) where request.operation == .refresh:
            sendAgentHub(on: connection)
        case .agentRequest(let request) where request.operation == .avatarStudio:
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true)
            let preview = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAMAAAAICAIAAACzjdIrAAAAEUlEQVR4nGMwSvgPQQxUYQEAzSMlmT9nbDQAAAAASUVORK5CYII=")!
            switch request.avatarCommand {
            case .resume: break
            case .design(let prompt, _, _, _, _) where prompt == "Blue scarf":
                result.avatarDesign = AvatarDesign(id: "review", image: preview, prompt: prompt, poses: AvatarDesign.presets)
            case .approve(let id) where id == "review":
                result.avatarProgress = "Creating poses…"
            case .status:
                result.avatarLookID = "test-draft"
                result.avatarSpritePNG = preview
            case .save(let id):
                result.avatarLookID = id
            case .close, .stop: break
            default:
                result = .init(clientRequestID: request.clientRequestID, ok: false, error: "Unexpected studio request.")
            }
            send(.agentResult(result), on: connection)
        case .agentRequest(let request) where request.operation == .attachmentService:
            if case .register(let size) = request.attachmentService {
                registerUpload(size: size, requestID: request.clientRequestID, relay: connection)
            }
        case .agentRequest(let request) where request.operation == .startThreadWithAttachments:
            do {
                guard let session = request.newSession, session.clientRequestID == request.clientRequestID,
                      let files = request.attachments, !files.isEmpty else { throw URLError(.cannotDecodeContentData) }
                receivedPhotos = try files.map { ref in
                    guard let encrypted = uploadedFiles[ref.ticket], encrypted.count == ref.size + 28 else {
                        throw URLError(.cannotDecodeContentData)
                    }
                    return try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: SymmetricKey(data: ref.key))
                }
                newSessionRequest = session
                let created = registerNewSession(for: session)
                send(.snapshot(currentSnapshot(activeSessionID: created.pendingID)), on: connection)
                send(.agentResult(.init(clientRequestID: request.clientRequestID, ok: true, sessionID: created.pendingID)), on: connection)
            } catch {
                send(.agentResult(.init(clientRequestID: request.clientRequestID, ok: false, error: error.localizedDescription)), on: connection)
            }
        case .agentRequest(let request) where request.operation == .deleteMessage:
            guard let session = request.messageSessionID, let deletion = request.messageDeletion,
                  var messages = dynamicMessagesBySession[session] ?? baseFixtures.messagesBySession[session],
                  let index = messages.firstIndex(where: { $0.id == deletion.messageID }) else {
                send(.agentResult(.init(clientRequestID: request.clientRequestID, ok: false, error: "Message unavailable.")), on: connection)
                return
            }
            messages[index].mergeAgentBubbleDeletions([deletion.key])
            dynamicMessagesBySession[session] = messages
            send(.agentResult(.init(clientRequestID: request.clientRequestID, ok: true, sessionID: session)), on: connection)
        case .agentRequest(let request) where request.operation == .setHookEnabled:
            if let name = request.hookName, let index = baseFixtures.agentHub?.agents.firstIndex(where: { $0.id == request.agentID }) {
                baseFixtures.agentHub?.agents[index].profile.hookSubscriptions.removeAll { $0 == name }
                if request.enabled == true { baseFixtures.agentHub?.agents[index].profile.hookSubscriptions.append(name) }
            }
            send(.agentResult(.init(clientRequestID: request.clientRequestID, ok: true, agentID: request.agentID)), on: connection)
            sendAgentHub(on: connection)
        case .agentRequest(let request) where request.operation == .sendMessage:
            let session = baseFixtures.agentHub?.agents.first { $0.id == request.agentID }?.primarySessionId ?? ""
            // Like a Mac, take a message once however often it is sent.
            if !userMessages.contains(where: { $0.clientMessageID == request.clientRequestID }) {
                userMessages.append(.init(clientMessageID: request.clientRequestID, sessionID: session, text: request.text ?? ""))
            }
            guard confirmsAgentMessages else { break }
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true,
                                            agentID: request.agentID, sessionID: session)
            result.messageID = request.clientRequestID
            send(.agentResult(result), on: connection)
        case .userMessage(let message):
            userMessages.append(message)
        case .subscribeSession(let request):
            send(.snapshot(currentSnapshot(activeSessionID: request.sessionID)),
                 on: connection)
        case .loadMoreMessages(let request):
            // The fixture window is the whole thread, so there is nothing older.
            send(.moreMessages(MoreMessagesPayload(
                clientRequestID: request.clientRequestID,
                sessionID: request.sessionID,
                messages: [],
                hasMore: false
            )), on: connection)
        case .newSessionRequest(let request):
            newSessionRequest = request
            let created = registerNewSession(for: request)
            send(.snapshot(currentSnapshot(activeSessionID: created.pendingID)), on: connection)
            queue.asyncAfter(deadline: .now() + 1.0) { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.completeNewSessionRedirect(
                    from: created.pendingID,
                    to: created.sessionID,
                    on: connection
                )
            }
        default:
            // pairRequest, apnsToken, userMessage, ping, … — decrypt and ignore.
            break
        }
    }

    private func debateReply(_ operation: DebateRequest) throws -> Data {
        let encoder = JSONEncoder()
        switch operation {
        case .image: throw CocoaError(.fileNoSuchFile)
        case .models:
            let model = AgentModel(provider: .codex, id: "planner", displayName: "Test planner")
            return try encoder.encode([AgentModelSection(id: "codex", title: "Codex", provider: .codex, models: [model])])
        case let .create(id, projectID, goal, _, host, reviewers):
            debateHost = host
            debateReviewers = reviewers
            let summary = SessionSummary(id: id.uuidString, projectId: projectID, title: goal, updatedAt: .now,
                                         isPinned: false, isArchived: false, threadLabel: ChatSession.codingPlanLabel)
            dynamicSessions.append(summary)
            debateVersion = DebatePlanVersion(id: UUID(), title: "Planner draft",
                                              markdown: "# Backup plan\n\nCopy files nightly.\n\n1. Pick a folder\n2. Schedule the copy")
            debateMessages = [.init(id: UUID(), speaker: "Planner", model: "Test planner", text: debateVersion?.markdown ?? "",
                                    display: "Draft from the Mac", versionID: debateVersion?.id)]
            return try encoder.encode(summary)
        case let .updateHost(_, host):
            debateHost = host
            return try encoder.encode(true)
        case let .updateReviewer(_, reviewer):
            if let index = debateReviewers.firstIndex(where: { $0.id == reviewer.id }) {
                debateReviewers[index] = reviewer
            }
            return try encoder.encode(true)
        case let .message(_, id, text):
            debateMessages.append(.init(id: id, speaker: "You", model: nil, text: text))
            return try encoder.encode(id)
        case let .read(id, _):
            let goal = dynamicSessions.first { $0.id == id }?.title ?? ""
            return try encoder.encode(DebateSnapshot(goal: goal, revision: UUID(), messages: debateMessages,
                                                     speaker: nil, liveText: nil, error: nil, approved: !debateImplementations.isEmpty,
                                                     versions: debateVersion.map { [$0] } ?? [],
                                                     approvedVersionID: debateImplementations.isEmpty ? nil : debateVersion?.id,
                                                     canResume: false, canImplement: debateVersion != nil,
                                                     implementationThreadIDs: debateImplementations,
                                                     reviewers: debateImplementations.isEmpty ? debateReviewers : nil,
                                                     hostOverride: debateHost, canEditHost: debateImplementations.isEmpty))
        case .stop, .resume:
            return try encoder.encode(true)
        case let .implement(sessionID, _, _, _):
            let projectID = dynamicSessions.first { $0.id == sessionID }?.projectId ?? UUID()
            let summary = SessionSummary(id: UUID().uuidString, projectId: projectID, title: "Implement backup plan",
                                         updatedAt: .now, isPinned: false, isArchived: false, isStreaming: true,
                                         threadLabel: ChatSession.implementationLabel)
            dynamicSessions.append(summary)
            debateImplementations.insert(summary.id, at: 0)
            return try encoder.encode(summary)
        }
    }

    // MARK: - Snapshot assembly

    private func sendAgentHub(on connection: NWConnection) {
        if let hub = baseFixtures.agentHub {
            send(.agentHubUpdate(.init(snapshot: hub)), on: connection)
        }
    }

    /// Builds a `snapshot` payload reflecting the current base fixtures plus
    /// any sessions that were created at runtime via `newSessionRequest`.
    private func currentSnapshot(activeSessionID: String?) -> SnapshotPayload {
        let sessions = baseFixtures.sessions + dynamicSessions
        let threadSummaries = baseFixtures.threadSummaries + dynamicThreadSummaries
        let messages = activeSessionID.flatMap { id in
            dynamicMessagesBySession[id] ?? baseFixtures.messagesBySession[id]
        }
        return SnapshotPayload(
            projects: baseFixtures.projects,
            sessions: sessions,
            branchBriefings: baseFixtures.branchBriefings,
            briefingPlans: baseFixtures.briefingPlans,
            briefingDocuments: baseFixtures.briefingDocuments,
            threadSummaries: threadSummaries,
            settings: settings,
            activeSessionID: activeSessionID,
            activeSessionMessages: messages,
            activeSessionHasMore: false,
            projectBranches: nil,
            usage: nil,
            hostMetrics: nil,
            runProfiles: nil,
            runTasks: nil,
            webProxy: nil,
            voiceCalls: baseFixtures.voiceCalls
        )
    }

    /// Materializes a fresh pending session + thread summary + canned transcript
    /// for a `newSessionRequest`. The real desktop first exposes a temporary
    /// pending-mobile id, then later redirects it to the agent's real session id
    /// after the stream result arrives; the mock mirrors that so navigation
    /// regressions around stale ids are covered.
    private func registerNewSession(for request: NewSessionRequestPayload) -> (pendingID: String, sessionID: String) {
        newSessionCounter += 1
        let sessionID = "sess-new-\(newSessionCounter)"
        let pendingID = "pending-mobile-ui-\(newSessionCounter)"
        let now = Date(timeIntervalSince1970: 1_716_000_000)
        let title = request.initialText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(60)
            .description ?? "New Thread"
        // The briefing detail's branch is plumbed through `preferredBranch`, but
        // the mock doesn't actually receive it on the wire — fall back to the
        // first briefing's branch for that project so the new thread lands in
        // the same briefing group the test is asserting against.
        let branch = baseFixtures.branchBriefings
            .first(where: { $0.projectId == request.projectID })?.branch ?? "main"

        let session = SessionSummary(
            id: pendingID,
            projectId: request.projectID,
            title: title,
            updatedAt: now,
            isPinned: false,
            isArchived: false
        )
        let summary = MobileThreadSummary(
            sessionId: pendingID,
            projectId: request.projectID,
            branch: branch,
            title: title,
            summary: "",
            updatedAt: now
        )
        var transcript: [ChatMessage] = []
        if let text = request.initialText, !text.isEmpty {
            transcript.append(ChatMessage(role: .user, content: text, timestamp: now))
        }
        transcript.append(ChatMessage(
            role: .assistant,
            content: "Assistant reply inside \(title).",
            isResponseComplete: true,
            timestamp: now
        ))

        dynamicSessions.append(session)
        dynamicThreadSummaries.append(summary)
        dynamicMessagesBySession[pendingID] = transcript
        return (pendingID, sessionID)
    }

    /// Completes the pending-mobile -> real-session transition that desktop
    /// sends after the agent returns its authoritative id.
    private func completeNewSessionRedirect(from pendingID: String, to sessionID: String, on connection: NWConnection) {
        guard let pendingSession = dynamicSessions.first(where: { $0.id == pendingID }) else { return }
        let finalSession = SessionSummary(
            id: sessionID,
            projectId: pendingSession.projectId,
            title: pendingSession.title,
            updatedAt: pendingSession.updatedAt,
            isPinned: pendingSession.isPinned,
            isArchived: pendingSession.isArchived,
            isStreaming: false,
            attention: pendingSession.attention,
            progress: pendingSession.progress,
            todos: pendingSession.todos,
            queuedMessages: pendingSession.queuedMessages,
            hasUncheckedCompletion: pendingSession.hasUncheckedCompletion
        )

        let pendingSummary = dynamicThreadSummaries.first { $0.sessionId == pendingID }
        let finalThreadSummary = MobileThreadSummary(
            sessionId: sessionID,
            projectId: pendingSummary?.projectId ?? pendingSession.projectId,
            branch: pendingSummary?.branch ?? "main",
            title: pendingSummary?.title ?? pendingSession.title,
            summary: pendingSummary?.summary ?? "",
            updatedAt: pendingSummary?.updatedAt ?? pendingSession.updatedAt
        )

        dynamicSessions.removeAll { $0.id == pendingID || $0.id == sessionID }
        dynamicSessions.append(finalSession)
        dynamicThreadSummaries.removeAll { $0.sessionId == pendingID || $0.sessionId == sessionID }
        dynamicThreadSummaries.append(finalThreadSummary)
        dynamicMessagesBySession[sessionID] = dynamicMessagesBySession.removeValue(forKey: pendingID)

        send(.sessionUpdate(SessionUpdatePayload(
            sessionID: sessionID,
            kind: .statusChanged,
            message: nil,
            isStreaming: false,
            summary: finalSession,
            previousSessionID: pendingID
        )), on: connection)
        send(.snapshot(currentSnapshot(activeSessionID: sessionID)), on: connection)
    }

    /// Seal `payload` for the mobile peer and send it as a binary WS message.
    private func send(_ payload: Payload, on connection: NWConnection) {
        guard let mobileKey = mobilePublicKey,
              let plaintext = try? JSONEncoder().encode(payload),
              let sealed = try? SessionCrypto.seal(
                  plaintext: plaintext,
                  sender: desktopIdentity.privateKey,
                  recipient: mobileKey
              )
        else { return }

        let envelope = Envelope(
            to: Self.hexString(mobileKey.rawRepresentation),
            from: desktopPublicKeyHex,
            nonce: sealed.nonce,
            ct: sealed.ciphertext
        )
        guard let raw = try? JSONEncoder().encode(envelope) else { return }

        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "send", metadata: [metadata])
        connection.send(content: raw, contentContext: context,
                        completion: .contentProcessed { _ in })
    }

    // MARK: - Hex helpers

    /// `RxCodeSync`'s own hex helpers are `internal`, so the mock keeps its own
    /// lowercase encoder/decoder that produces an identical representation.
    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func data(fromHex hex: String) -> Data? {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let byte = UInt8(String(chars[index..<index + 2]), radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index += 2
        }
        return Data(bytes)
    }
}

/// Minimal mutex so the listener's state handler can hand a start-up error back
/// to the waiting `start()` call without a data-race warning.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
