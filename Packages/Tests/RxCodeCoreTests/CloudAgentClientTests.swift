import Foundation
import Synchronization
import Testing
@testable import RxCodeCore

@Suite("Cloud Agent API")
struct CloudAgentClientTests {
    @Test func cloudEventsPersistAndRotateTokensSeparately() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://events.example")!, session: session) { _ in "fixture" }
        var settings = try await api.eventSettings(agentId: "nova")
        #expect(settings.sources == ["github_issue"])
        #expect(settings.intervalMinutes == 5)
        #expect(settings.autoReplyToEmail)
        settings.sources.append("webhook")
        settings.intervalMinutes = 30
        settings.autoReplyToEmail = false
        let saved = try await api.saveEventSettings(agentId: "nova", settings: settings)
        #expect(saved == settings)
        let token = try await api.rotateEventWebhookToken(agentId: "nova")
        #expect(token == "fixture-token")
        #expect(api.eventWebhookURL(agentId: "nova").absoluteString == "https://events.example/api/webhooks/cloud-agent-events/nova")
        let calls = CloudAgentTestURLProtocol.requests.withLock { $0.filter { $0.host == "events.example" } }
        #expect(calls.map(\.method) == ["GET", "PATCH", "POST"])
        let sent = try JSONDecoder().decode([String: JSONValue].self, from: calls[1].body)
        #expect(sent == ["sources": .array([.string("github_issue"), .string("webhook")]),
                         "autoReplyToEmail": .bool(false), "intervalMinutes": .number(30)])
    }

    @Test func localMailboxUsesTheLocalAgentRouteAndPreservesReviewStatus() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://local-mail.example")!, session: session) { _ in "signed-in" }
        let id = UUID()
        let info = try await client.localMailbox(agentID: id)
        #expect(info.mailbox == nil)
        #expect(info.domain == "agents.example")
        let result = try await client.claimLocalMailbox(agentID: id, localPart: "helper")
        #expect(result.status == "pending_review")
        #expect(result.address == "helper@agents.example")
        let calls = CloudAgentTestURLProtocol.requests.withLock { $0.filter { $0.host == "local-mail.example" } }
        #expect(calls.map(\.method) == ["GET", "POST"])
        #expect(calls.allSatisfy { $0.path == "/api/v1/agent/cloud/local-agents/\(id.uuidString)/mailbox" })
        let body = try JSONDecoder().decode([String: String].self, from: #require(calls.last).body)
        #expect(body == ["localPart": "helper"])
    }

    @Test func groupMentionReplacesOnlyTheTokenAtTheCaret() throws {
        let member = try JSONDecoder().decode(CloudConversationMember.self, from: Data(
            #"{"memberId":"a","memberType":"agent","memberKey":"agent:a","role":"member","name":"Nova Agent","slug":"nova"}"#.utf8
        ))
        let prefix = "👋 Please ask @no"
        let mention = try #require(CloudAgentMention(draft: prefix + " about this", cursor: prefix.utf16.count))
        #expect(mention.token.query == "no")
        let result = mention.inserting(member)
        #expect(result.text == "👋 Please ask @nova about this")
        #expect(result.cursor == "👋 Please ask @nova ".utf16.count)
        #expect(member.isMentioned(in: result.text))
        #expect(!member.isMentioned(in: "user@nova.example or @nova-2"))
        #expect(CloudAgentMention(draft: "email@", cursor: 6) == nil)
        #expect(CloudAgentMention(draft: "@nova ", cursor: 6) == nil)
    }

    @Test func sendsAnAttachmentOnlyMessageAfterUploadingToStorage() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://flowcy.example")!, session: session) { refresh in
            refresh ? "refreshed-token" : "signed-in-token"
        }

        let attachment = try await client.uploadAttachment(
            conversationId: "conversation",
            filename: "note.txt",
            contentType: "text/plain",
            data: Data("note".utf8)
        )
        let message = try await client.postMessage(
            conversationId: "conversation",
            attachmentIds: [attachment.id],
            clientMessageId: "stable-message-id"
        )

        #expect(message.text.isEmpty)
        #expect(message.clientMessageId == "stable-message-id")
        #expect(message.attachments.map(\.filename) == ["note.txt"])

        let requests = CloudAgentTestURLProtocol.requests.withLock {
            $0.filter { $0.host == "flowcy.example" || $0.host == "storage.example" }
        }
        #expect(requests.map(\.path) == [
            "/api/v1/agent/cloud/attachments/presign",
            "/api/v1/agent/cloud/attachments/presign",
            "/blob",
            "/api/v1/agent/cloud/conversations/conversation/messages",
        ])
        #expect(requests.map(\.authorization) == [
            "Bearer signed-in-token", "Bearer refreshed-token", nil, "Bearer signed-in-token",
        ])
        let presign = try #require(requests.first(where: { $0.authorization == "Bearer refreshed-token" }))
        let presignBody = try JSONDecoder().decode([String: JSONValue].self, from: presign.body)
        #expect(presignBody["conversationId"] == .string("conversation"))
        #expect(presignBody["sizeBytes"] == .number(4))
        let upload = try #require(requests.first(where: { $0.path == "/blob" }))
        #expect(upload.method == "PUT")
        #expect(upload.contentType == "text/plain")
        #expect(upload.signedHeader == "private")
        let post = try #require(requests.last)
        let postBody = try JSONDecoder().decode([String: JSONValue].self, from: post.body)
        #expect(postBody["text"] == .string(""))
        #expect(postBody["attachmentIds"] == .array([.string("attachment")]))
        #expect(postBody["clientMessageId"] == .string("stable-message-id"))
    }

    @Test func rendersServerSetupAndSendsOnlyTheRequestedToolChange() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://setup.example")!, session: session) { _ in "test" }
        let setup = try await client.setup(agentId: "nova", skipped: ["future"])
        #expect(setup.steps.map(\.id) == ["future", "profile"])
        #expect(setup.steps.first?.statusLabel == "Deferred")
        #expect(setup.summary.completed == 1)
        let agent = try await client.setFlowcyTools(agentId: "nova", enabled: false)
        #expect(agent.flowcyToolsEnabled == false)
        #expect(agent.capacities == ["editAgent", "voiceChat", "future"])
        let requests = CloudAgentTestURLProtocol.requests.withLock { $0.filter { $0.host == "setup.example" } }
        #expect(requests.first?.query == "skipped=future")
        let patch = try #require(requests.last)
        #expect(patch.method == "PATCH")
        let body = try JSONDecoder().decode([String: JSONValue].self, from: patch.body)
        #expect(body == ["flowcyToolsEnabled": .bool(false)])
    }

    @Test func refinesAnimatedPosesAndReadsLiveStatus() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://studio.example")!, session: session) { _ in "test" }
        _ = try await client.createStickerPack(agentId: "nova", poses: ["idle", "working"],
                                                prompt: nil, refinement: "Blue scarf", transparent: true)
        let live = try await client.avatarStatus(agentId: "nova")
        #expect(live.isRunning)
        #expect(live.activeGeneration?.stage == "loading_reference")
        let sprite = try #require(live.stickerPack?.poses["working"])
        #expect(sprite.coordinates(frame: 6).column == 2)
        #expect(sprite.coordinates(frame: 6).row == 1)
        _ = try await client.stickerSheet(agentId: "nova", sprite: sprite)
        let requests = CloudAgentTestURLProtocol.requests.withLock { $0.filter { $0.host == "studio.example" } }
        let request = try #require(requests.first)
        let body = try JSONDecoder().decode([String: JSONValue].self, from: request.body)
        #expect(body["mode"] == .string("refine"))
        #expect(body["poses"] == .array([.string("idle"), .string("working")]))
        #expect(body["animated"] == .bool(true))
        #expect(body["refinement"] == .string("Blue scarf"))
        #expect(requests.last?.query == "key=test.png")
        #expect(requests.last?.authorization == "Bearer test")
    }

    @Test func wrapsSinglePoseAnimationsAcrossRows() {
        let sprite = CloudStickerSprite(sheetUrl: "/sheet", columns: 2, rows: 2, rowIndex: nil,
                                        frameCount: 4, frameDurationMs: 120)
        #expect((0..<5).map { sprite.coordinates(frame: $0).row } == [0, 0, 1, 1, 0])
        #expect((0..<5).map { sprite.coordinates(frame: $0).column } == [0, 1, 0, 1, 0])
    }

    @Test func liveSessionRespectsOriginAndFeature() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://sessions.example")!, session: session) { _ in "signed-in-token" }
        let url = try await client.liveSession(agentId: "nova", feature: .voiceChat)
        #expect(url.path == "/voice")
        await #expect(throws: CloudAgentClientError.invalidResponse) {
            try await client.liveSession(agentId: "nova", feature: .remoteDesktop)
        }
    }

    @Test func readsTheQueuedPortraitFromTheAvatarResponse() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://profile.example")!, session: session) { _ in
            "signed-in-token"
        }

        let contact = try await client.generateAvatar(agentId: "nova", prompt: "Illustrated portrait")

        #expect(contact.id == "nova")
        #expect(contact.avatarStatus == "queued")
        #expect(contact.capacities == nil)
        let request = try #require(CloudAgentTestURLProtocol.requests.withLock {
            $0.first { $0.host == "profile.example" }
        })
        #expect(request.method == "POST")
        let body = try JSONDecoder().decode([String: JSONValue].self, from: request.body)
        #expect(body["prompt"] == .string("Illustrated portrait"))
    }

    @Test func recoversReadForCachedMessageWithoutNewMessages() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://read.example")!, session: session) { _ in "token" }
        var events = client.events(conversationId: "read", afterSeq: 3).makeAsyncIterator()
        let event = await events.next()
        guard case .agentRead(let receipt) = event else {
            Issue.record("Missing agent read on reconnect")
            return
        }
        #expect(receipt.messageId == "earlier")
        #expect(receipt.seq == 2)
        #expect(receipt.readAt == "2026-12-11T00:00:30.123Z")
    }

    @Test func loadsHistoryWhenTheRealtimeTicketEndpointIsMissing() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://unavailable-ws.example")!, session: session) { _ in
            "signed-in-token"
        }

        var events = client.events(conversationId: "history").makeAsyncIterator()
        let history = await events.next()
        if case .messages(let messages, let position) = history {
            #expect(messages.map(\.text) == ["Existing message"])
            #expect(position == 1)
        } else {
            Issue.record("Expected conversation history before opening the realtime ticket")
        }
        if case .reconnecting = await events.next() {
            let paths = CloudAgentTestURLProtocol.requests.withLock {
                $0.filter { $0.host == "unavailable-ws.example" }.map(\.path)
            }
            #expect(paths.prefix(2).elementsEqual([
                "/api/v1/agent/cloud/conversations/history/messages",
                "/api/v1/agent/cloud/ws-ticket",
            ]))
        } else {
            Issue.record("A missing ticket endpoint must not revoke conversation membership")
        }
    }

    @Test func defaultsToFlowcyProductionEndpoint() {
        let client = CloudAgentClient { _ in nil }
        #expect(CloudAgentClient.defaultBaseURL.absoluteString == "https://www.flowcy.dev")
        #expect(client.webSocketBaseURL.absoluteString == "https://www.flowcy.dev")
    }

    @Test func decodesTheMailboxFailureFromItsWireField() throws {
        let email = try JSONDecoder().decode(CloudAgentEmailRecord.self, from: Data("""
            {
              "id": "failed-message", "direction": "outbound",
              "fromAddress": "nova@example.test", "toAddresses": ["recipient@example.test"],
              "subject": "Notes", "textBody": "Here are the notes", "status": "failed",
              "error": "Delivery failed", "createdAt": "2026-12-11T00:00:00Z"
            }
            """.utf8))
        #expect(email.errorMessage == "Delivery failed")
    }
}

private final class CloudAgentTestURLProtocol: URLProtocol, @unchecked Sendable {
    struct Request: Sendable {
        let host: String?
        let query: String?
        let path: String
        let method: String?
        let authorization: String?
        let contentType: String?
        let signedHeader: String?
        let body: Data
    }

    static let requests = Mutex<[Request]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let record = Request(
            host: url.host,
            query: url.query,
            path: url.path,
            method: request.httpMethod,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            contentType: request.value(forHTTPHeaderField: "Content-Type"),
            signedHeader: request.value(forHTTPHeaderField: "X-Amz-Acl"),
            body: bodyData()
        )
        Self.requests.withLock { $0.append(record) }
        let result = response(for: record)
        let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func response(for request: Request) -> (status: Int, body: String) {
        switch request.path {
        case "/api/v1/agent/cloud/agents/nova/events":
            if request.method == "POST" { return (200, #"{"token":"fixture-token"}"#) }
            if request.method == "PATCH" {
                return (200, #"{"settings":{"sources":["github_issue","webhook"],"intervalMinutes":30,"autoReplyToEmail":false,"hasWebhookToken":false}}"#)
            }
            return (200, #"{"settings":{"sources":["github_issue"],"intervalMinutes":5,"autoReplyToEmail":true,"hasWebhookToken":false}}"#)
        case let path where path.contains("/local-agents/"):
            if request.method == "GET" {
                return (200, #"{"domain":"agents.example","mailbox":null}"#)
            }
            return (202, """
                {"mailbox":{"id":"box","agentId":"local:abc","address":"helper@agents.example",
                 "localPart":"helper","domain":"agents.example","status":"pending_review"}}
                """)
        case "/api/v1/agent/cloud/agents/nova/sessions":
            if String(decoding: request.body, as: UTF8.self).contains("voiceChat") {
                return (200, #"{"url":"https://sessions.example/voice"}"#)
            }
            return (200, #"{"url":"https://other.example/screen"}"#)
        case "/api/v1/agent/cloud/attachments/presign":
            guard request.authorization == "Bearer refreshed-token" else { return (401, "{}") }
            return (201, """
                {
                  "attachment": {"id": "attachment", "filename": "note.txt", "contentType": "text/plain", "sizeBytes": 4},
                  "upload": {"url": "https://storage.example/blob", "method": "PUT", "headers": {"X-Amz-Acl": "private"}}
                }
                """)
        case "/api/v1/agent/cloud/conversations/read/messages":
            return (200, """
                {"messages":[], "lastSeq":3, "replyState":{"messageId":"newer","turns":[],
                 "latestRead":{"messageId":"earlier","seq":2,"readAt":"2026-12-11T00:00:30.123Z"}}}
                """)
        case "/api/v1/agent/cloud/conversations/history/messages":
            return (200, """
                {"messages":[{"id":"prior","conversationId":"history","seq":1,
                  "senderType":"agent","senderId":"nova","senderName":"Nova","text":"Existing message",
                  "mentionedAgentIds":[],"attachments":[],"createdAt":"2026-12-11T00:00:00Z"}],"lastSeq":1}
                """)
        case "/api/v1/agent/cloud/ws-ticket":
            return (404, "{}")
        case "/blob":
            return (200, "")
        case "/api/v1/agent/cloud/conversations/conversation/messages":
            return (201, """
                {
                  "message": {
                    "id": "message", "conversationId": "conversation", "seq": 1,
                    "senderType": "user", "senderId": "user", "senderName": "You",
                    "clientMessageId": "stable-message-id", "text": "", "mentionedAgentIds": [],
                    "createdAt": "2026-12-11T00:00:00Z",
                    "attachments": [{"id": "attachment", "filename": "note.txt", "contentType": "text/plain", "sizeBytes": 4}]
                  }
                }
                """)
        case "/api/v1/agent/cloud/agents/nova/setup":
            return (200, """
                {"steps":[
                  {"id":"future","title":"Future","description":"New step","action":"Open","destination":"future",
                   "statusLabel":"Deferred","state":"deferred","fallbackPath":"/dashboard/agents"},
                  {"id":"profile","title":"Role","description":"Setup","action":"View","destination":"profile",
                   "statusLabel":"Done","state":"done"}],
                 "summary":{"completed":1,"total":2,"remaining":0}}
                """)
        case "/api/v1/agent/cloud/agents/nova":
            return (200, """
                {"agent":{"id":"nova","name":"Nova","slug":"nova","instructions":"","status":"active",
                 "tag":"Cloud","initials":"N","avatarStatus":"none","flowcyToolsEnabled":false,"capacities":["editAgent","voiceChat","future"]}}
                """)
        case "/api/v1/agent/cloud/agents/nova/avatar/status":
            return (200, """
                {"agent":{"id":"nova","name":"Nova","slug":"nova","instructions":"","status":"active",
                 "tag":"Cloud","initials":"N","avatarStatus":"ready"},
                 "activeGeneration":{"id":"run","stage":"loading_reference","title":"Working",
                 "status":"pending","isCurrent":false},"history":[],
                 "stickerPack":{"poses":{"working":{"sheetUrl":"/avatar?key=test.png","columns":4,"rows":4,
                 "rowIndex":1,"frameCount":4,"frameDurationMs":150}}}}
                """)
        case "/api/v1/agent/cloud/agents/nova/avatar":
            return (202, """
                {
                  "jobId": "portrait-job",
                  "profile": {
                    "id": "nova", "name": "Nova", "slug": "nova",
                    "instructions": "", "status": "active", "tag": "Cloud",
                    "initials": "N", "avatarStatus": "queued"
                  }
                }
                """)
        default:
            return (404, "{}")
        }
    }

    private func bodyData() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while stream.hasBytesAvailable {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        return data
    }
}
