import Foundation
import Testing
@testable import RxCodeCore

@Suite("Cloud Agent API")
struct CloudAgentClientTests {
    @Test func socketPosesAreConversationScopedOrderedAndEphemeral() throws {
        var state = CloudConversationPoses(conversationId: "group")
        let now = try Date.ISO8601FormatStyle().parse("2026-12-12T09:00:00Z")
        func frame(_ id: String, _ pose: String, age: Int = 0, conversation: String = "group") throws -> CloudAgentClient.SocketFrame {
            let timestamp = now.addingTimeInterval(TimeInterval(-age)).ISO8601Format(.init(includingFractionalSeconds: true))
            let payload = #"{"type":"agent_pose","agentId":"\#(id)","conversationId":"\#(conversation)","pose":"\#(pose)","updatedAt":"\#(timestamp)"}"#
            return try JSONDecoder().decode(CloudAgentClient.SocketFrame.self, from: Data(payload.utf8))
        }
        #expect(try state.receive(frame("a", "thinking", conversation: "other"), now: now) == nil)
        #expect(try state.receive(frame("a", "custom-INVALID"), now: now) == nil)
        #expect(try state.receive(frame("a", "working", age: 91), now: now) == nil)
        #expect(try state.receive(frame("a", "thinking", age: 5), now: now) == .agentPoses(["a": "thinking"]))
        #expect(try state.receive(frame("b", "custom-review", age: 2), now: now)
            == .agentPoses(["a": "thinking", "b": "custom-review"]))
        #expect(try state.receive(frame("a", "idle"), now: now) == .agentPoses(["a": "idle", "b": "custom-review"]))
        #expect(try state.receive(frame("a", "working", age: 4), now: now) == nil)
        #expect(state.expire(now: now.addingTimeInterval(89)) == .agentPoses(["a": "idle"]))
        #expect(state.expire(now: now.addingTimeInterval(90)) == .agentPoses([:]))
    }

    @Test func reactionExpiryRespectsServerDeadlineAndRejectsLateReplay() throws {
        var state = CloudConversationPoses(conversationId: "group")
        let now = try Date.ISO8601FormatStyle().parse("2026-12-12T09:00:01Z")
        let payload = #"{"type":"agent_pose","agentId":"a","conversationId":"group","pose":"happy","updatedAt":"2026-12-12T09:00:00Z","expiresAt":"2026-12-12T09:00:04.000Z"}"#
        let frame = try JSONDecoder().decode(CloudAgentClient.SocketFrame.self, from: Data(payload.utf8))
        #expect(state.receive(frame, now: now) == .agentPoses(["a": "happy"]))
        #expect(state.nextExpiry == now.addingTimeInterval(3))
        #expect(state.expire(now: now.addingTimeInterval(3)) == .agentPoses([:]))
        #expect(state.receive(frame, now: now.addingTimeInterval(4)) == nil)
        #expect(state.nextExpiry == nil)
    }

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
        #expect(mention.matches(in: [member]) == [member])
        #expect(CloudAgentMention(draft: "@AG", cursor: 3)?.matches(in: [member]) == [member])
        #expect(CloudAgentMention(draft: "@x", cursor: 2)?.matches(in: [member]) == [])
        let result = mention.inserting(member)
        #expect(result.text == "👋 Please ask @nova about this")
        #expect(result.cursor == "👋 Please ask @nova ".utf16.count)
        #expect(member.isMentioned(in: result.text))
        #expect(!member.isMentioned(in: "user@nova.example or @nova-2"))
        #expect(CloudAgentMention(draft: "email@", cursor: 6) == nil)
        #expect(CloudAgentMention(draft: "@nova ", cursor: 6) == nil)
    }

    @Test func cloudMentionsPreserveProjectIdentityReplyAndSpacing() throws {
        let member = CloudConversationMember(memberType: "agent", memberId: "agent-1", memberKey: "agent:1",
                                             role: "member", name: "Nova", slug: "nova", status: "active")
        let project = ProjectMentionCandidate(id: "p1", name: "Nova Workspace", scope: .flowcyAccount, scopeID: "me")
        let draft = "👋 @no next"
        let active = try #require(CloudAgentMention(draft: draft, cursor: "👋 @no".utf16.count, members: [member], projects: []))
        #expect(active.options(members: [member], projects: [project]) == [.agent(member), .project(project)])
        let selected = active.completing(.project(project), projects: [])
        #expect(selected.text == "👋 @Nova Workspace next")
        #expect(selected.cursor == "👋 @Nova Workspace ".utf16.count)
        #expect(CloudAgentMention(draft: selected.text, cursor: selected.cursor, members: [member], projects: selected.projects) == nil)
        let resolved = CloudChatMentions(text: selected.text, members: [member], projects: selected.projects, accountID: "me")
        #expect(resolved.agentIDs.isEmpty)
        #expect(resolved.projects.map(\.id) == ["p1"])
        let metadata = try #require(CloudChatMentions.metadata(projects: resolved.projects, replyQuote: "Review it"))
        #expect(metadata["replyQuote"]?.stringValue == "Review it")
        #expect(metadata["projectMentions"]?.arrayValue?.first?.objectValue?["id"]?.stringValue == "p1")
        let edited = CloudChatMentions(text: "@nova hello", members: [member], projects: selected.projects, accountID: "me")
        #expect(edited.agentIDs == ["agent-1"])
        #expect(edited.projects.isEmpty)
        let other = CloudChatMentions(text: selected.text, members: [], projects: selected.projects, accountID: "other")
        #expect(other.projects.isEmpty)
        let agent = active.completing(.agent(member), projects: [])
        #expect(agent.text == "👋 @nova next")
        #expect(agent.cursor == "👋 @nova ".utf16.count)
        #expect(CloudAgentMention(draft: agent.text, cursor: agent.cursor, members: [member], projects: []) == nil)
        let numeric = ProjectMentionCandidate(id: "p2", name: "123", scope: .flowcyAccount, scopeID: "me")
        let end = try #require(CloudAgentMention(draft: "@1", cursor: 2, members: [], projects: []))
        let completed = end.completing(.project(numeric), projects: [])
        #expect(completed.text == "@123 ")
        #expect(completed.cursor == 5)
    }

    private func live2DFiles() throws -> [String: Data] {
        let motions = Dictionary(uniqueKeysWithValues: AvatarDesign.presets.map {
            ($0, [["File": "motions/\($0).motion3.json"]])
        })
        let references: [String: Any] = ["Moc": "avatar.moc3", "Textures": Live2DAvatar.layers.map { "textures/\($0).png" },
                                         "Motions": motions]
        var files = Dictionary(uniqueKeysWithValues: Live2DAvatar.files.map { ($0, Data($0.utf8)) })
        files["avatar.model3.json"] = try JSONSerialization.data(withJSONObject: ["Version": 3, "FileReferences": references])
        files["avatar.moc3"] = Data("MOC3".utf8) + Data(repeating: 0, count: 64)
        return files
    }

    @MainActor @Test func publishesTheFinishedLive2DRigUsingOnlySignedStorageUploads() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://rig.example")!, session: session) { _ in "owner" }
        let files = try live2DFiles()
        var counts = [Int]()
        let contact = try await client.publishLive2D(agentId: "nova", files: files) { counts.append($0) }
        #expect(contact.avatarLive2D?.version == "published")
        #expect(counts == Array(1...files.count))
        let calls = CloudAgentTestURLProtocol.requests.withLock {
            $0.filter { $0.host == "rig.example" || $0.host == "upload.rig.example" }
        }
        let api = calls.filter { $0.host == "rig.example" }
        #expect(api.count == 2)
        #expect(api.allSatisfy { $0.authorization == "Bearer owner" && $0.method == "POST" })
        let sizes = try JSONDecoder().decode([String: [String: Int]].self, from: #require(api.first).body)
        #expect(sizes == ["files": files.mapValues(\.count)])
        let commit = try JSONDecoder().decode([String: String].self, from: #require(calls.last).body)
        #expect(commit == ["uploadId": "ticket"])
        let uploads = calls.filter { $0.host == "upload.rig.example" }
        #expect(uploads.count == files.count)
        #expect(Set(uploads.map(\.path)) == Set(files.keys.map { "/put/" + $0 }))
        #expect(uploads.allSatisfy { $0.authorization == nil && $0.method == "PUT" && $0.signedHeader == "private" })
    }

    @Test func rejectsUnlistedFilesAndDoesNotCommitAfterAStorageFailure() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://bad-rig.example")!, session: session) { _ in "owner" }
        var files = try live2DFiles()
        files["extra.txt"] = Data([1])
        await #expect(throws: CocoaError.self) { _ = try await client.publishLive2D(agentId: "nova", files: files) }
        files.removeValue(forKey: "extra.txt")
        await #expect(throws: CloudAgentClientError.requestFailed(status: 403, message: "File upload failed (403).")) {
            _ = try await client.publishLive2D(agentId: "nova", files: files)
        }
        let api = CloudAgentTestURLProtocol.requests.withLock { $0.filter { $0.host == "bad-rig.example" } }
        #expect(api.count == 1)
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

    @Test func designUploadsReferencesBeforeRequestingOnePreviewAndApprovesByID() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = CloudAgentClient(baseURL: URL(string: "https://design.example")!, session: session) { _ in "refreshed-token" }
        let custom = try #require(AvatarDesign.customID("  Playing Guitar "))
        #expect(custom == "custom-playing-guitar")
        #expect(AvatarDesign.validExtras([custom]))
        #expect(!AvatarDesign.validExtras([custom, custom]))
        #expect(AvatarDesign.customID("Idle") == nil)
        #expect(AvatarDesign.customID("../invalid") == nil)
        _ = try await client.designAvatar(agentId: "nova", poses: [custom], prompt: nil, refinement: "Raise paw",
                                         transparent: true, references: [Data([1,2,3])])
        _ = try await client.approveAvatar(agentId: "nova", designID: "review")
        let calls = CloudAgentTestURLProtocol.requests.withLock { $0.filter { $0.host == "design.example" } }
        #expect(calls.map(\.path) == ["/api/v1/agent/cloud/attachments/presign",
                                     "/api/v1/agent/cloud/agents/nova/avatar/design",
                                     "/api/v1/agent/cloud/agents/nova/avatar/design"])
        let bodies = try calls.map { try JSONDecoder().decode([String: JSONValue].self, from: $0.body) }
        #expect(bodies[1]["referenceIds"] == .array([.string("attachment")]))
        #expect(bodies[1]["poses"] == .array([.string(custom)]))
        #expect(bodies[1]["approve"] == nil)
        #expect(bodies[2] == ["approve": .string("review")])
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

@Suite("Cloud tool marketplace")
struct CloudToolsTests {
    @Test func disabledGrantAndCustomFields() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://headers.example")!, session: session) { _ in "account" }
        let grants = try await api.mcpGrants(agentId: "nova", includeDisabled: true)
        #expect(grants.first?.id == "c")
        #expect(grants.first?.grant.enabled == false)
        let entry = try JSONDecoder().decode(CloudMCPMarketplaceEntry.self, from: Data("""
            {"id":"docs","title":"Documents","slug":"docs","transport":"sse","authType":"custom_headers",
             "authConfig":{"fields":[
               {"key":"X-Key","target":"header","label":"Key","prefix":"Key ","required":true,"secret":true},
               {"key":"org","target":"query","label":"Organization","required":false,"secret":false}
             ]}}
            """.utf8))
        await #expect(throws: CloudAgentClientError.self) {
            try await api.connectMCP(entry: entry, label: nil, secret: nil, values: [:])
        }
        _ = try await api.connectMCP(entry: entry, label: nil, secret: nil,
                                     values: ["header:X-Key": "sample", "query:org": "test"])
        let calls = CloudAgentTestURLProtocol.requests.withLock { $0.filter { $0.host == "headers.example" } }
        #expect(calls.count == 2)
        let sent = try #require(calls.last)
        let body = try JSONDecoder().decode([String: JSONValue].self, from: sent.body)
        #expect(body["credentials"] == .object([
            "headers": .object(["X-Key": .string("Key sample")]),
            "queryParams": .object(["org": .string("test")])
        ]))
    }

    @Test func browserExchangeAndGrantUseSeparateRequests() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAgentTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://market.example")!, session: session) { _ in "account" }
        let entries = try await api.mcpCatalog()
        #expect(entries.map(\.id) == ["docs"])
        let entry = try #require(entries.first)
        let flow = MCPOAuthFlow(session: session)
        let login = try await flow.beginCloud(entry: entry, clientID: nil)
        let items = URLComponents(url: login.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.contains(URLQueryItem(name: "scope", value: "read write")))
        #expect(items.contains(URLQueryItem(name: "code_challenge_method", value: "S256")))
        #expect(items.contains(URLQueryItem(name: "redirect_uri", value: MCPOAuthFlow.redirectURI)))
        let forged = URL(string: "rxcode://mcp/oauth/callback?state=wrong&code=wrong")!
        await #expect(throws: MCPOAuthFlow.AuthError.self) { try await flow.redeem(login, callback: forged) }
        let callback = URL(string: "rxcode://mcp/oauth/callback?state=\(login.state)&code=fixture")!
        let token = try await flow.redeem(login, callback: callback)
        let server = try await api.connectMCP(entry: entry, label: "Docs", secret: token.accessToken, values: [:])
        try await api.setMCPGrant(agentId: "nova", connectionId: server.id, enabled: true)
        let calls = CloudAgentTestURLProtocol.requests.withLock {
            $0.filter { ["market.example", "oauth.example"].contains($0.host ?? "") }
        }
        #expect(calls.map(\.method) == ["GET", "GET", "POST", "POST", "PUT"])
        let exchange = try #require(calls.first { $0.path == "/token" })
        #expect(exchange.authorization == nil)
        #expect(String(decoding: exchange.body, as: UTF8.self).contains("code_verifier=\(login.verifier)"))
        let connect = try #require(calls.first { $0.path.hasSuffix("/mcp-connections") })
        let body = try JSONDecoder().decode([String: JSONValue].self, from: connect.body)
        #expect(body["credentials"] == .object(["bearerToken": .string("access")]))
        let grant = try #require(calls.last)
        let access = try JSONDecoder().decode([String: JSONValue].self, from: grant.body)
        #expect(access == ["connectionId": .string("c"), "enabled": .bool(true)])
    }
}
