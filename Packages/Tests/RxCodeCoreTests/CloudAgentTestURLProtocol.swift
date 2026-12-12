import Foundation
import Synchronization
@testable import RxCodeCore

final class CloudAgentTestURLProtocol: URLProtocol, @unchecked Sendable {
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
        case "/api/v1/mcp-marketplace":
            if request.query?.contains("cursor=next") == true {
                return (200, """
                    {"items":[{"id":"docs","slug":"docs","title":"Documents","transport":"http","authType":"oauth",
                    "config":{"url":"https://docs.example/mcp"},"authConfig":{"oauth":{"mode":"static","clientId":"client",
                    "authorizationUrl":"https://oauth.example/authorize","tokenUrl":"https://oauth.example/token",
                    "scopes":["read","write"]}}}]}
                    """)
            }
            return (200, """
                {"items":[{"id":"local","slug":"local","title":"Local","transport":"stdio","authType":"none"}],
                "pagination":{"nextCursor":"next"}}
                """)
        case "/token":
            return (200, #"{"access_token":"access","refresh_token":"private","token_type":"Bearer"}"#)
        case "/api/v1/agent/cloud/mcp-connections":
            return (201, """
                {"connection":{"id":"c","marketplaceEntryId":"docs","label":"Docs","status":"connected","discoveredTools":[]}}
                """)
        case "/api/v1/agent/cloud/agents/nova/mcp-grants":
            if request.method == "GET", request.query == "includeDisabled=true" {
                return (200, """
                    {"grants":[{"grant":{"agentId":"nova","connectionId":"c","enabled":false},
                    "connection":{"id":"c","label":"Docs","status":"connected"},
                    "entry":{"id":"docs","title":"Docs","slug":"docs"}}]}
                    """)
            }
            return (200, "{}")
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
        case "/api/v1/agent/cloud/agents/nova/avatar/import":
            if (try? JSONDecoder().decode([String: String].self, from: request.body))?["uploadId"] == "ticket" {
                return (200, """
                    {"profile":{"id":"nova","name":"Nova","slug":"nova","instructions":"","status":"active",
                     "tag":"Cloud","initials":"N","avatarStatus":"ready","avatarLive2D":{"version":"published",
                     "modelUrl":"model","mocUrl":"moc","textureUrls":{},"motionUrls":{},"archiveUrl":"archive"}}}
                    """)
            }
            let uploads = Live2DAvatar.files.map { name in
                #""\#(name)":{"url":"https://upload.\#(request.host!)/put/\#(name)","headers":{"X-Amz-Acl":"private"}}"#
            }
            return (200, #"{"uploadId":"ticket","uploads":{\#(uploads.joined(separator: ","))}}"#)
        case let path where path.hasPrefix("/put/"):
            if request.host == "upload.bad-rig.example", path.hasSuffix("avatar.moc3") { return (403, "") }
            return (200, "")
        case "/api/v1/agent/cloud/attachments/presign":
            guard request.authorization == "Bearer refreshed-token" else { return (401, "{}") }
            let uploadHost = request.host == "design.example" ? "references.example" : "storage.example"
            return (201, """
                {
                  "attachment": {"id": "attachment", "filename": "note.txt", "contentType": "text/plain", "sizeBytes": 4},
                  "upload": {"url": "https://\(uploadHost)/blob", "method": "PUT", "headers": {"X-Amz-Acl": "private"}}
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
        case "/api/v1/agent/cloud/agents/nova/avatar", "/api/v1/agent/cloud/agents/nova/avatar/design":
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
