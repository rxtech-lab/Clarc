import Foundation
import Synchronization
import Testing
@testable import RxCodeCore

@Suite("Cloud Agent API")
struct CloudAgentClientTests {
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
        let request = try #require(CloudAgentTestURLProtocol.requests.withLock {
            $0.first { $0.host == "profile.example" }
        })
        #expect(request.method == "POST")
        let body = try JSONDecoder().decode([String: JSONValue].self, from: request.body)
        #expect(body["prompt"] == .string("Illustrated portrait"))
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
        case "/api/v1/agent/cloud/attachments/presign":
            guard request.authorization == "Bearer refreshed-token" else { return (401, "{}") }
            return (201, """
                {
                  "attachment": {"id": "attachment", "filename": "note.txt", "contentType": "text/plain", "sizeBytes": 4},
                  "upload": {"url": "https://storage.example/blob", "method": "PUT", "headers": {"X-Amz-Acl": "private"}}
                }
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
