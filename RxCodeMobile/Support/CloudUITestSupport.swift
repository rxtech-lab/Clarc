#if DEBUG
import Foundation
import UIKit

/// In-process HTTP fixture used only by the cloud UI test launch mode.
/// It exercises the production cloud client and editors with no desktop connection.
final class CloudUITestProtocol: URLProtocol, @unchecked Sendable {
    /// Signed-in fixture account; it owns the board so cards stay editable.
    static let userID = "ui-test-user"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reviewingAvatar = false
    nonisolated(unsafe) private static var generatedAvatar = false
    private static let agents = [
        (name: "Nova", slug: "nova", bio: "Research and source review", avatarStatus: "none"),
        (name: "Sage", slug: "sage", bio: "Planning and follow-up", avatarStatus: "failed")
    ]

    private static func directConversation(id: String, name: String) -> [String: Any] {
        [
            "id": "direct-\(id)", "kind": "direct", "lastSeq": 0, "lastReadSeq": 0,
            "maxExchangeTurns": 6, "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z",
            "members": [["memberType": "agent", "memberId": id, "name": name,
                         "memberKey": "agent:\(id)", "role": "member"]]
        ]
    }
    nonisolated(unsafe) private static var eventSettings: [String: Any] = [
        "sources": ["github_pull_request", "webhook"], "intervalMinutes": 15,
        "autoReplyToEmail": false, "hasWebhookToken": true
    ]
    nonisolated(unsafe) private static var localMailboxes: [String: [String: String]] = [:]
    nonisolated(unsafe) private static var createdAgents: [[String: Any]] = []
    nonisolated(unsafe) private static var testGroup: [String: Any]?
    nonisolated(unsafe) private static var tasks: [[String: Any]] = []
    nonisolated(unsafe) private static var stories: [[String: Any]] = []
    nonisolated(unsafe) private static var interruptedActivityReads = 0
    private static func avatarFixture(data: Data, preview: Bool) -> Data {
        guard preview, let sheet = UIImage(data: data)?.cgImage,
              let cell = sheet.cropping(to: CGRect(x: 0, y: 0, width: sheet.width / 6, height: sheet.height / 8))
        else { return data }
        return UIImage(cgImage: cell).pngData() ?? data
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "cloud-ui.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private func requestBody() -> [String: Any] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    override func startLoading() {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let path = request.url!.path
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        var object: Any
        var status = 200
        if path == "/api/v1/agent/cloud/contacts" {
            let agents = Self.agents
            let contacts: [[String: Any]] = agents.map { agent in
                var contact: [String: Any] = [
                    "id": agent.slug, "name": agent.name, "slug": agent.slug, "initials": String(agent.name.prefix(1)),
                    "bio": agent.bio, "instructions": "", "status": "active", "tag": "Cloud",
                    "avatarStatus": agent.avatarStatus
                ]
                if agent.slug == "nova" {
                    contact["capacities"] = ["chat", "editAgent", "setup", "events", "memory", "schedules", "notebook", "email",
                                             "mcp", "stop", "clearMessages", "archiveAgent", "futureFeature"]
                    contact["mailbox"] = ["address": "nova@assistant.rxlab.app", "status": "active"]
                }
                return contact
            }
            let members = agents.map { agent in [
                "memberType": "agent", "memberId": agent.slug, "name": agent.name,
                "memberKey": "agent:\(agent.slug)", "role": "member", "slug": agent.slug, "status": "active"
            ] }
            var groups: [[String: Any]] = [[
                "id": "cloud-group-studio", "kind": "group", "title": "Studio Planning",
                "members": members, "lastSeq": 2, "lastReadSeq": 0, "maxExchangeTurns": 6,
                "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z"
            ]]
            if let group = Self.testGroup { groups.append(group) }
            if ProcessInfo.processInfo.arguments.contains("-uitest-hide-cloud-groups") { groups = [] }
            object = ["contacts": contacts + Self.createdAgents,
                      "directConversations": [Self.directConversation(id: "nova", name: "Nova")], "groups": groups]
        } else if path == "/api/v1/agent/cloud/conversations/groups", request.httpMethod == "POST" {
            let body = requestBody()
            let ids = body["agentIds"] as? [String] ?? []
            let members = Self.agents.filter { ids.contains($0.slug) }.map { agent in [
                "memberType": "agent", "memberId": agent.slug, "name": agent.name,
                "memberKey": "agent:\(agent.slug)", "role": "member"
            ] }
            let group: [String: Any] = [
                "id": "cloud-group-created", "kind": "group", "title": body["title"] as? String ?? "",
                "members": members, "lastSeq": 0, "lastReadSeq": 0, "maxExchangeTurns": 6,
                "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z"
            ]
            Self.testGroup = group
            object = ["conversation": group]
        } else if path == "/api/v1/agent/cloud/conversations/cloud-group-created", var group = Self.testGroup {
            if request.httpMethod == "DELETE" {
                Self.testGroup = nil
                object = ["id": "cloud-group-created", "deleted": true]
            } else {
                group["title"] = requestBody()["title"] as? String
                Self.testGroup = group
                object = ["conversation": group]
            }
        } else if path.hasPrefix("/api/v1/agent/cloud/conversations/cloud-group-created/") {
            object = ["messages": [], "lastSeq": 0]
        } else if path.contains("/local-agents/"), path.hasSuffix("/mailbox") {
            if request.httpMethod == "POST" {
                let name = requestBody()["localPart"] as? String ?? ""
                Self.localMailboxes[path] = ["id": "local-mailbox", "agentId": "local:planner", "localPart": name,
                                             "domain": "agents.example", "address": name + "@agents.example", "status": "active"]
            }
            object = ["domain": "agents.example", "mailbox": Self.localMailboxes[path] as Any? ?? NSNull()]
        } else if path.hasPrefix("/api/v1/agent/cloud/agents/nova/avatar") {
            if request.httpMethod == "GET", path.hasSuffix("/avatar"),
               let url = Bundle.main.url(forResource: "mobile-pet-cat", withExtension: "png"),
               let data = try? Data(contentsOf: url) {
                let data = Self.avatarFixture(data: data, preview: request.url?.query == "key=preview")
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: ["Content-Type": "image/png"])!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            if request.httpMethod == "POST" {
                let body = requestBody()
                if Self.reviewingAvatar, body["approve"] as? String == "review" {
                    Self.generatedAvatar = true
                    Self.reviewingAvatar = false
                } else {
                    Self.reviewingAvatar = body["poses"] as? [String] == ["idle", "working", "thinking", "wave"]
                        && body["transparent"] as? Bool == true
                }
            } else if request.httpMethod == "PATCH" {
                Self.generatedAvatar = requestBody()["storageKey"] as? String != "original"
            }
            var poses: [String: Any] = [:]
            for (row, name) in ["idle", "working", "thinking", "resting", "wave", "walking", "happy", "surprised"].enumerated() {
                poses[name] = ["sheetUrl": "/avatar?key=cat", "columns": 6, "rows": 8,
                               "rowIndex": row, "frameCount": 6, "frameDurationMs": 160]
            }
            let contact: [String: Any] = [
                "id": "nova", "name": "Nova", "slug": "nova", "initials": "N", "instructions": "",
                "status": "active", "tag": "Cloud", "avatarStatus": "ready", "avatarSticker": ["poses": poses],
                "mailbox": ["address": "nova@assistant.rxlab.app", "status": "active"]
            ]
            var history: [[String: Any]] = [["id": "first", "title": "Original look", "stage": "complete",
                "status": "succeeded", "storageKey": "original", "isCurrent": !Self.generatedAvatar]]
            if Self.reviewingAvatar {
                history.insert(["id": "review", "title": "Design", "stage": "complete", "status": "succeeded",
                                "designPlan": ["idle", "working", "thinking", "wave"],
                                "storageKey": "preview", "isCurrent": false], at: 0)
            } else if Self.generatedAvatar {
                history.insert(["id": "second", "title": "Core poses", "stage": "complete",
                                "status": "succeeded", "isCurrent": true], at: 0)
            }
            object = ["agent": contact, "profile": contact, "history": history]
        } else if path == "/api/v1/agent/cloud/agents/nova/events" {
            if request.httpMethod == "PATCH" {
                Self.eventSettings.merge(requestBody()) { _, new in new }
            }
            object = ["settings": Self.eventSettings]
        } else if path == "/api/v1/agent/cloud/agents/nova/setup" {
            object = ["steps": [], "summary": ["completed": 4, "total": 4, "remaining": 0]]
        } else if path == "/api/v1/agent/cloud/conversations/direct-nova/messages", request.httpMethod == "POST" {
            let body = requestBody()
            let message: [String: Any] = [
                "id": "nova-sent", "conversationId": "direct-nova", "seq": 3, "senderType": "user",
                "senderId": Self.userID, "senderName": "You", "text": body["text"] ?? "",
                "clientMessageId": body["clientMessageId"] ?? "", "attachments": [],
                "mentionedAgentIds": body["mentionedAgentIds"] ?? [], "metadata": body["metadata"] ?? [:],
                "createdAt": "2026-01-01T00:00:02Z"
            ]
            object = ["message": message]
        } else if path == "/api/v1/agent/cloud/conversations/direct-nova/messages", request.httpMethod == "GET" {
            let messages: [[String: Any]] = [
                ["id": "nova-question", "conversationId": "direct-nova", "seq": 1, "senderType": "user",
                 "senderId": Self.userID, "senderName": "You", "text": "How did the build go?",
                 "mentionedAgentIds": [], "attachments": [], "createdAt": "2026-01-01T00:00:00Z"],
                ["id": "nova-answer", "conversationId": "direct-nova", "seq": 2, "senderType": "agent",
                 "senderId": "nova", "senderName": "Nova", "text": "The build passed. The preview is ready.",
                 "mentionedAgentIds": [], "attachments": [], "createdAt": "2026-01-01T00:00:01Z"]
            ]
            object = ["messages": messages, "lastSeq": 2]
        } else if path == "/api/v1/agent/cloud/agents", request.httpMethod == "POST" {
            var agent = requestBody()
            let name = agent["name"] as? String ?? ""
            agent["id"] = "created"
            agent["slug"] = name.lowercased()
            agent["initials"] = String(name.prefix(1))
            agent["avatarStatus"] = "none"
            agent["status"] = "active"
            agent["tag"] = "Cloud"
            Self.createdAgents.append(agent)
            status = 201
            object = ["agent": agent]
        } else if path == "/api/v1/agent/cloud/conversations/direct",
                  let id = requestBody()["agentId"] as? String,
                  let name = Self.agents.first(where: { $0.slug == id })?.name
                    ?? (Self.createdAgents.first(where: { $0["id"] as? String == id })?["name"] as? String) {
            object = ["conversation": Self.directConversation(id: id, name: name)]
        } else if path.hasPrefix("/api/v1/agent/cloud/conversations/direct-"), path.hasSuffix("/messages") {
            object = ["messages": [], "lastSeq": 0]
        } else if path == "/api/v1/agent/models" {
            object = ["models": [
                ["modelId": "anthropic/claude-sonnet-4.6", "alias": "Claude Sonnet 4.6", "provider": "gateway"],
                ["modelId": "openai/gpt-5.4", "alias": "GPT-5.4", "provider": "gateway"]
            ]]
        } else if path == "/api/v1/agent/cloud/conversations/cloud-group-studio/messages", request.httpMethod == "GET" {
            let afterSeq = Int(query?.first(where: { $0.name == "afterSeq" })?.value ?? "") ?? 0
            let messages: [[String: Any]] = [
                [
                    "id": "studio-1", "conversationId": "cloud-group-studio", "seq": 1,
                    "senderType": "agent", "senderId": "nova", "senderName": "Nova",
                    "text": "I can review the reference material for the studio plan.",
                    "mentionedAgentIds": [], "attachments": [], "createdAt": "2026-01-01T00:00:00Z"
                ],
                [
                    "id": "studio-2", "conversationId": "cloud-group-studio", "seq": 2,
                    "senderType": "agent", "senderId": "sage", "senderName": "Sage",
                    "text": "I’ll turn the findings into milestones.",
                    "mentionedAgentIds": [], "attachments": [], "createdAt": "2026-01-01T00:01:00Z"
                ]
            ]
            object = ["messages": Array(messages.dropFirst(max(0, afterSeq))), "lastSeq": messages.count]
        } else if path == "/api/v1/agent/cloud/ws-ticket" {
            status = 503
            object = ["error": "The UI fixture provides conversation history over HTTP."]
        } else if path == "/api/v1/agent/cloud/conversations/cloud-group-studio/read" {
            object = ["ok": true]
        } else if path == "/api/v1/agent/chat" {
            let draft = ###"{"title":"Support offline work","details":"## Acceptance criteria\nBoard data remains available offline.","type":"Bug","priority":"urgent","version":"v2.0.0","size":"m","tags":[]}"###
            let events: [[String: Any]] = [["type": "text", "text": draft], ["type": "finish"]]
            let data = events.map { try! JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/x-ndjson"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        } else if path == "/api/v1/agent/draft" {
            object = ["title": "Support offline work", "details": "## Acceptance criteria\nBoard data remains available offline."]
        } else if path.hasSuffix("/board-views"), request.httpMethod == "GET" {
            object = ["views": [], "revision": 0]
        } else if path.hasSuffix("/activity"), request.httpMethod == "GET" {
            if ProcessInfo.processInfo.arguments.contains("-uitest-interrupted-task-refresh"), Self.interruptedActivityReads < 2 {
                Self.interruptedActivityReads += 1
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            object = ["items": []]
        } else if path == "/api/v1/devices" {
            object = [["id": "cf8c1089-8a5d-47f9-bcd2-bcfe4c0a1691", "name": "Offline Work Mac"]]
        } else if path == "/api/v1/docs/repositories/quick-search" {
            let search = query?.first(where: { $0.name == "q" })?.value ?? ""
            var projects = [["id": "quick-search-project", "displayName": "Cloud Workspace"]]
            if ProcessInfo.processInfo.arguments.contains("-uitest-project-mention-results") {
                projects.append(contentsOf: (1...6).map { index in
                    ["id": "quick-search-project-\(index)", "displayName": "Cloud Workflow \(index)"]
                })
            }
            object = ["items": projects.filter { project in
                search.isEmpty || project["displayName"]?.localizedCaseInsensitiveContains(search) == true
            }]
        } else if path == "/api/v1/docs/repositories" {
            if ProcessInfo.processInfo.arguments.contains("-uitest-project-cards") {
                object = ["items": [
                    ["id": "A0000000-0000-0000-0000-000000000001", "name": "Alpha Project"],
                    ["id": "B0000000-0000-0000-0000-000000000002", "name": "Beta Project"]
                ]]
            } else {
                var project = ["id": "project", "name": "Cloud Project"]
                if ProcessInfo.processInfo.arguments.contains("-uitest-feature-navigation") {
                    project["repositoryFullName"] = "rxtech-lab/rxcode"
                }
                object = ["items": [project]]
            }
        } else if request.httpMethod == "POST" || request.httpMethod == "PATCH" {
            let body = requestBody()
            let id = request.httpMethod == "POST" ? UUID().uuidString : request.url!.lastPathComponent
            let isStory = path.contains("/stories")
            // PATCH bodies carry only changed fields; merge them like the real API instead of
            // replacing the stored row (which would drop the title and other unchanged fields).
            var row: [String: Any] = [:]
            if request.httpMethod == "PATCH",
               let existing = (isStory ? Self.stories : Self.tasks).first(where: { $0["id"] as? String == id }) {
                row = existing
            }
            row.merge(body) { _, new in new }
            row["id"] = id
            if isStory {
                Self.stories.removeAll { $0["id"] as? String == id }
                Self.stories.append(row)
            } else {
                Self.tasks.removeAll { $0["id"] as? String == id }
                Self.tasks.append(row)
            }
            object = row
        } else {
            object = [
                "stories": Self.stories, "tasks": Self.tasks,
                "members": [["userId": Self.userID, "name": "UI Test"]],
                "role": "owner", "currentUserId": Self.userID
            ]
        }
        let data = try! JSONSerialization.data(withJSONObject: object)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
