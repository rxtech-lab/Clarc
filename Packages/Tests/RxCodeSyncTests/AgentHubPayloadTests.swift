import CoreGraphics
import Foundation
import ImageIO
import RxCodeCore
import Testing
@testable import RxCodeSync

@Suite("Agent hub and screen sharing payloads")
struct AgentHubPayloadTests {
    private func roundTrip(_ payload: Payload) throws -> (json: String, decoded: Payload) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        return (String(decoding: data, as: UTF8.self), try decoder.decode(Payload.self, from: data))
    }

    @Test func avatarDesignAndApprovalAreSeparatePairedCommands() throws {
        var request = AgentRequestPayload(operation: .avatarStudio, agentID: UUID())
        request.avatarSessionID = UUID()
        let images = [Data([1, 2]), Data([3, 4])]
        request.avatarCommand = .design(prompt: "Smile", referenceID: "cat", images: images,
                                        poses: ["custom-dancing"], single: "custom-dancing")
        guard case .agentRequest(let decoded) = try roundTrip(.agentRequest(request)).decoded,
              case .design(_, _, let received, let poses, let single) = decoded.avatarCommand else {
            Issue.record("Missing design request")
            return
        }
        #expect(received == images)
        #expect(poses == ["custom-dancing"])
        #expect(single == "custom-dancing")
        var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true)
        result.avatarDesign = AvatarDesign(id: "plan", image: images[0], prompt: "Smile", poses: poses)
        guard case .agentResult(let preview) = try roundTrip(.agentResult(result)).decoded else {
            Issue.record("Missing design")
            return
        }
        #expect(preview.avatarDesign?.image == images[0])
        #expect(preview.avatarLookID == nil)
        request.avatarCommand = .approve(id: "plan")
        guard case .agentRequest(let approval) = try roundTrip(.agentRequest(request)).decoded,
              case .approve(let id) = approval.avatarCommand else {
            Issue.record("Missing approval")
            return
        }
        #expect(id == preview.avatarDesign?.id)
    }

    @Test func avatarStudioPreservesDraftSessionAndPreview() throws {
        var request = AgentRequestPayload(operation: .avatarStudio, agentID: UUID())
        request.avatarSessionID = UUID()
        request.avatarDesignerKey = "codex:test"
        request.avatarImageKey = "local:sample"
        request.avatarCommand = .design(prompt: "Blue scarf", referenceID: "dog-buddy",
                                        images: [Data([42])], poses: ["custom-dance"], single: "wave")
        guard case .agentRequest(let decoded) = try roundTrip(.agentRequest(request)).decoded,
              case .design(let prompt, let reference, let images, let poses, let single) = decoded.avatarCommand else {
            Issue.record("Missing avatar generation request")
            return
        }
        #expect(decoded.operation == .avatarStudio)
        #expect(decoded.agentID == request.agentID)
        #expect(decoded.avatarSessionID == request.avatarSessionID)
        #expect(decoded.avatarDesignerKey == request.avatarDesignerKey)
        #expect(decoded.avatarImageKey == request.avatarImageKey)
        #expect(prompt == "Blue scarf")
        #expect(reference == "dog-buddy")
        #expect(images == [Data([42])])
        #expect(poses == ["custom-dance"])
        #expect(single == "wave")

        var review = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true)
        review.avatarDesign = AvatarDesign(id: "review", image: images[0], prompt: prompt, poses: poses)
        guard case .agentResult(let proposal) = try roundTrip(.agentResult(review)).decoded,
              let design = proposal.avatarDesign else {
            Issue.record("Missing avatar design")
            return
        }
        request.avatarCommand = .approve(id: design.id)
        guard case .agentRequest(let approval) = try roundTrip(.agentRequest(request)).decoded,
              case .approve(let id) = approval.avatarCommand else {
            Issue.record("Missing avatar approval")
            return
        }
        #expect(id == "review")

        var result = AgentResultPayload(clientRequestID: decoded.clientRequestID, ok: true)
        result.avatarLookID = UUID().uuidString
        result.avatarSpritePNG = Data([1, 2, 3])
        guard case .agentResult(let preview) = try roundTrip(.agentResult(result)).decoded else {
            Issue.record("Missing avatar preview")
            return
        }
        #expect(preview.clientRequestID == request.clientRequestID)
        #expect(preview.avatarLookID == result.avatarLookID)
        #expect(preview.avatarSpritePNG == result.avatarSpritePNG)
        #expect(preview.avatarProgress == nil)
    }

    @Test func mobileGroupCommandKeepsComposerAndMemberIDs() throws {
        let groupID = UUID()
        let messageID = UUID()
        let id = UUID()
        let raw = """
        {"type":"agent_request","data":{"operation":"projectGroup","clientRequestID":"\(id)",
          "groupCommand":{"action":"send","id":"\(messageID)","groupID":"\(groupID)","cloud":false,
          "recipientID":"member","text":"Review"}}}
        """
        guard case .agentRequest(let request) = try JSONDecoder().decode(Payload.self, from: Data(raw.utf8)) else {
            Issue.record("Expected a group command")
            return
        }
        #expect(request.clientRequestID == id)
        #expect(request.groupCommand?.id == messageID)
        #expect(request.groupCommand?.groupID == groupID)
        #expect(request.groupCommand?.recipientID == "member")
        var response = AgentResultPayload(clientRequestID: id, ok: true)
        response.members = [.init(id: "member", name: "Bea", cloud: false)]
        response.groups = []
        guard case .agentResult(let result) = try roundTrip(.agentResult(response)).decoded else {
            Issue.record("Expected a group directory")
            return
        }
        #expect(result.members == response.members)
        #expect(result.groups == [])
    }

    @Test("the hub update round trips with agents, memory, jobs and schedules")
    func hubUpdateRoundTrip() throws {
        let agent = AgentProfile(name: "Atlas", agent: TaskAgentConfig(provider: .claudeCode, model: "claude-opus-5-5"))
        var schedule = ScheduledTask(name: "Brief", prompt: "Summarize", cronExpression: "0 8 * * *")
        schedule.agentId = agent.id
        let snapshot = AgentHubSnapshot(
            agents: [AgentHubAgent(profile: agent, modelLabel: "Opus", primarySessionId: "s1",
                                   lastMessagePreview: "Hi", isStreaming: true, isUsingComputer: true, capacities: ["chat", "future"])],
            memory: [AgentMemoryNote(agentId: agent.id, content: "Likes tea", kind: .preference)],
            jobs: [AgentJob(agentId: agent.id, kind: .scheduled, title: "Brief", prompt: "Summarize", scheduleId: schedule.id)],
            schedules: [schedule],
            remoteAccess: AgentRemoteAccessPolicy(allowsViewing: true, allowsControl: true),
            canCaptureScreen: true
        )
        let (json, decoded) = try roundTrip(.agentHubUpdate(AgentHubUpdatePayload(snapshot: snapshot, seq: 7)))
        #expect(json.contains(#""type":"agent_hub_update""#))
        guard case .agentHubUpdate(let update) = decoded else {
            Issue.record("Expected agent_hub_update")
            return
        }
        #expect(update.snapshot.agents.first?.capacities == ["chat", "future"])
        #expect(update.seq == 7)
        #expect(update.snapshot.agents.first?.profile.name == "Atlas")
        #expect(update.snapshot.memory(for: agent.id).first?.content == "Likes tea")
        #expect(update.snapshot.jobs(for: agent.id).first?.scheduleId == schedule.id)
        #expect(update.snapshot.schedules(for: agent.id).first?.agentId == agent.id)
        #expect(update.snapshot.remoteAccess.allowsControl)
        #expect(update.snapshot.agent(id: agent.id)?.isUsingComputer == true)
    }

    @Test("pet sprites round trip and oversized or missing artwork leaves the profile usable")
    func petSpriteSync() throws {
        let profile = AgentProfile(name: "Atlas", petLookId: "custom")
        let sprite = Data([1, 2, 3])
        let activity = AgentActivitySnapshot(activity: .celebrating, expiresAt: Date(timeIntervalSince1970: 100))
        let reaction = PetReaction(pose: "custom-review", expiresAt: Date(timeIntervalSince1970: 500))
        let agent = AgentHubAgent(profile: profile, modelLabel: "", petSpritePNG: sprite, petActivity: activity,
                                  petModelID: "custom", petReaction: reaction, petCustomPoses: ["custom-review"])
        let data = try JSONEncoder().encode(agent)
        let restored = try JSONDecoder().decode(AgentHubAgent.self, from: data)
        #expect(restored.petSpritePNG == sprite)
        #expect(restored.petActivity == activity)
        #expect(restored.petModelID == "custom" && restored.petReaction == reaction)
        #expect(restored.petCustomPoses == ["custom-review"])
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for value in [nil, Data(repeating: 0, count: AgentHubAgent.maximumAvatarBytes + 1).base64EncodedString()] {
            fields["petSpritePNG"] = value
            let decoded = try JSONDecoder().decode(AgentHubAgent.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(decoded.profile.petLookId == "custom" && decoded.petSpritePNG == nil)
        }
    }

    @Test("pet motion follows the active agent and settles after a job finishes")
    func petActivity() {
        let owner = UUID(), helper = UUID()
        let end = Date(timeIntervalSince1970: 100)
        var job = AgentJob(agentId: owner, kind: .collaboration, title: "Review", prompt: "", status: .running, targetAgentId: helper)
        func activity(_ id: UUID, busy: Bool = false, at date: Date = .now) -> AgentActivity {
            AgentActivitySnapshot(agentId: id, isBusy: busy, jobs: [job]).current(at: date)
        }
        #expect(activity(owner) == .waiting)
        #expect(activity(owner, busy: true) == .working)
        #expect(activity(helper) == .working)
        job.finish(.succeeded, summary: nil, at: end)
        #expect(activity(owner, at: end) == .celebrating)
        #expect(activity(owner, at: end.addingTimeInterval(90)) == .idle)
        job.finish(.failed, summary: nil, at: end)
        #expect(activity(owner, at: end) == .failed)
        #expect(activity(helper, at: end) == .idle)
    }

    @Test("agent voice modes sync and older profiles default to realtime")
    func agentVoiceMode() throws {
        for mode in AgentVoiceMode.allCases {
            let profile = AgentProfile(name: "Atlas", voiceMode: mode)
            let record = AgentHubAgent(profile: profile, modelLabel: "Agent")
            let data = try JSONEncoder().encode(record)
            #expect(try JSONDecoder().decode(AgentHubAgent.self, from: data).profile.voiceMode == mode)
        }
        let legacy = Data(#"{"id":"\#(UUID().uuidString)","name":"Atlas"}"#.utf8)
        #expect(try JSONDecoder().decode(AgentProfile.self, from: legacy).voiceMode == .codexRealtime)
    }

    @Test("a hub snapshot from an older desktop decodes with defaults")
    func olderSnapshot() throws {
        let snapshot = try JSONDecoder().decode(AgentHubSnapshot.self, from: Data("{}".utf8))
        #expect(snapshot == AgentHubSnapshot())
    }

    @Test("call identity follows workspace and unique session or explicit profile")
    func callIdentity() throws {
        let look = Data([1, 2])
        let first = AgentHubAgent(profile: AgentProfile(name: "Blue"), modelLabel: "", primarySessionId: "first", avatarPNG: look)
        var second = AgentHubAgent(profile: AgentProfile(name: "Blue"), modelLabel: "", primarySessionId: "second")
        let thread = VoiceCallConversation.thread(projectID: UUID(), sessionID: "first", provider: .codex, workspaceID: "work")
        let old = VoiceCallInvitation(origin: .agent, host: "mac", endpoints: ["phone"], conversation: thread, title: "Blue", expiresAt: .now)
        let legacy = try JSONDecoder().decode(VoiceCallInvitation.self, from: JSONEncoder().encode(old))
        let legacyProfile = try JSONDecoder().decode(AgentHubAgent.self, from: JSONEncoder().encode(second))
        #expect(legacy.agentProfileID == nil && legacyProfile.avatarPNG == nil)
        var hub = AgentHubSnapshot(workspaceID: "work", agents: [first, second])
        #expect(hub.agent(for: legacy)?.avatarPNG == look)
        second.primarySessionId = "first"
        hub.agents[1] = second
        #expect(hub.agent(for: legacy) == nil)
        var identified = legacy
        identified.agentProfileID = second.id
        #expect(hub.agent(for: identified)?.id == second.id)
        hub.workspaceID = "other"
        #expect(hub.agent(for: identified) == nil)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
        for invalid in ["%", Data(repeating: 0, count: AgentHubAgent.maximumAvatarBytes + 1).base64EncodedString()] {
            json["avatarPNG"] = invalid
            let decoded = try JSONDecoder().decode(AgentHubAgent.self, from: JSONSerialization.data(withJSONObject: json))
            #expect(decoded.id == first.id && decoded.avatarPNG == nil)
        }
    }

    @Test("requests keep their operation and an unknown operation decodes as unsupported")
    func requestRoundTrip() throws {
        let request = AgentRequestPayload(operation: .sendMessage, agentID: UUID(), text: "Book a table")
        let (json, decoded) = try roundTrip(.agentRequest(request))
        #expect(json.contains(#""type":"agent_request""#))
        guard case .agentRequest(let value) = decoded else {
            Issue.record("Expected agent_request")
            return
        }
        #expect(value.operation == .sendMessage)
        #expect(value.text == "Book a table")
        #expect(value.clientRequestID == request.clientRequestID)

        let future = Data(#"{"clientRequestID":"\#(UUID().uuidString)","operation":"teleport"}"#.utf8)
        #expect(try JSONDecoder().decode(AgentRequestPayload.self, from: future).operation == .unsupported)
    }

    @Test("available events and the switch for one survive sync")
    func agentHooks() throws {
        let hook = AgentHookInfo(name: "thread.created", title: "New thread", summary: "A thread starts.", systemImage: "plus.bubble")
        let (_, hub) = try roundTrip(.agentHubUpdate(.init(snapshot: AgentHubSnapshot(hooks: [hook], recognizesRepeatedMessages: true))))
        guard case .agentHubUpdate(let update) = hub else {
            Issue.record("Expected agent_hub_update")
            return
        }
        #expect(update.snapshot.hooks == [hook])
        #expect(update.snapshot.recognizesRepeatedMessages == true)
        let sent = AgentRequestPayload(operation: .setHookEnabled, agentID: UUID(), enabled: false, hookName: hook.name)
        guard case .agentRequest(let request) = try roundTrip(.agentRequest(sent)).decoded else {
            Issue.record("Expected agent_request")
            return
        }
        #expect(request.operation == .setHookEnabled)
        #expect(request.hookName == hook.name)
        #expect(request.enabled == false)
    }

    @Test("one caption and ordered attachment references survive sync")
    func orderedAttachments() throws {
        let refs = ["first", "second"].map {
            AgentAttachmentReference(ticket: $0, key: Data(repeating: 1, count: 32), filename: "Photo.jpg", size: 1024)
        }
        let (_, decoded) = try roundTrip(.agentRequest(.init(operation: .sendAttachment,
            text: "Compare these photos", attachments: refs)))
        guard case .agentRequest(let request) = decoded else {
            Issue.record("Expected an attachment request")
            return
        }
        #expect(request.text == "Compare these photos")
        #expect(request.attachments?.map(\.ticket) == ["first", "second"])
        #expect(request.attachment == nil)
        #expect(AgentAttachmentTransfer.endpoint.host == "www.flowcy.dev")
    }

    @Test("photo-only thread requests preserve the project, first-turn settings and image order")
    func photoOnlyNewThread() throws {
        let session = NewSessionRequestPayload(projectID: UUID(), initialText: "", selectedAgentProvider: .codex,
                                               selectedModel: "model-a", selectedEffort: "high", permissionMode: .auto)
        let references = ["before", "after"].map {
            AgentAttachmentReference(ticket: $0, key: Data(repeating: 2, count: 32), filename: "Photo.webp", size: 1024)
        }
        var request = AgentRequestPayload(clientRequestID: session.clientRequestID, operation: .startThreadWithAttachments,
                                          attachments: references)
        request.newSession = session
        guard case .agentRequest(let received) = try roundTrip(.agentRequest(request)).decoded else {
            Issue.record("Expected an agent request for a new thread")
            return
        }
        #expect(received.operation == .startThreadWithAttachments)
        let settings = try #require(received.newSession)
        #expect(received.clientRequestID == session.clientRequestID)
        #expect(settings.clientRequestID == received.clientRequestID)
        #expect(settings.projectID == session.projectID)
        #expect(settings.initialText == "")
        #expect(settings.selectedAgentProvider == .codex)
        #expect(settings.selectedModel == "model-a")
        #expect(settings.selectedEffort == "high")
        #expect(settings.permissionMode == .auto)
        #expect(received.attachments?.map(\.ticket) == ["before", "after"])
    }

    @Test("older phones can start a text thread without first-turn settings")
    func legacyTextNewThread() throws {
        let requestID = UUID()
        let projectID = UUID()
        let json = """
            {"type":"new_session_request","data":{
            "clientRequestID":"\(requestID)","projectID":"\(projectID)","initialText":"Review this change"}}
            """
        guard case .newSessionRequest(let request) = try JSONDecoder().decode(Payload.self, from: Data(json.utf8)) else {
            Issue.record("Expected a legacy new session request")
            return
        }
        #expect(request.clientRequestID == requestID)
        #expect(request.projectID == projectID)
        #expect(request.initialText == "Review this change")
        #expect(request.selectedAgentProvider == nil)
    }

    @Test("attachment preparation converts image bytes to WebP regardless of the filename")
    func preparesImageUpload() throws {
        let context = try #require(CGContext(data: nil, width: 2304, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: 2304, height: 128))
        let image = try #require(context.makeImage())
        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))

        for name in ["photo.png", "photo.bin"] {
            let upload = try AgentAttachmentTransfer.prepareUpload(png as Data, filename: name)
            #expect(upload.filename == "photo.webp")
            #expect(upload.isImage)
            #expect(WebPEncoder.isWebP(upload.data))
            #expect(upload.data.count < png.length)
            let source = try #require(CGImageSourceCreateWithData(upload.data as CFData, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(decoded.width == 2048)
        }
    }

    @Test("attachments keep document bytes and reject unreadable images")
    func rejectsImageFallback() throws {
        let data = Data("A text attachment".utf8)
        let upload = try AgentAttachmentTransfer.prepareUpload(data, filename: "notes.txt")
        #expect(upload.filename == "notes.txt")
        #expect(upload.data == data)
        #expect(!upload.isImage)
        #expect(throws: AgentAttachmentTransfer.TransferError.self) {
            try AgentAttachmentTransfer.prepareUpload(data, filename: "photo.png")
        }
        #expect(throws: AgentAttachmentTransfer.TransferError.self) {
            try AgentAttachmentTransfer.prepareUpload(data, filename: "photo", requiresImage: true)
        }
    }

    @Test("the paired Mac can return a signed upload for the phone")
    func attachmentRegistrationRoundTrip() throws {
        let request = AgentRequestPayload(operation: .attachmentService, attachmentService: .register(size: 4096))
        let (_, decodedRequest) = try roundTrip(.agentRequest(request))
        guard case .agentRequest(let received) = decodedRequest,
              case .register(let size) = received.attachmentService else {
            Issue.record("Expected attachment registration")
            return
        }
        #expect(size == 4096)
        var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true)
        let signedURL = try #require(URL(string: "https://storage.example/file?signature=123"))
        result.registration = .init(ticket: "test", upload: .init(url: signedURL, headers: ["Content-Type": "application/octet-stream"]))
        let (_, decodedResult) = try roundTrip(.agentResult(result))
        guard case .agentResult(let response) = decodedResult else {
            Issue.record("Expected signed upload response")
            return
        }
        #expect(response.registration?.ticket == "test")
        #expect(response.registration?.upload.url == signedURL)
        #expect(response.registration?.upload.headers == ["Content-Type": "application/octet-stream"])
    }

    @Test("frames carry their JPEG bytes intact")
    func frameRoundTrip() throws {
        let session = UUID()
        let bytes = Data((0..<512).map { UInt8($0 % 256) })
        let frame = ScreenFramePayload(sessionID: session, seq: 3, displayID: 1, jpeg: bytes, width: 1280, height: 800,
                                       cursorX: 0.5, cursorY: 0.25)
        let (json, decoded) = try roundTrip(.screenFrame(frame))
        #expect(json.contains(#""type":"screen_frame""#))
        guard case .screenFrame(let value) = decoded else {
            Issue.record("Expected screen_frame")
            return
        }
        #expect(value.jpeg == bytes)
        #expect(value.sessionID == session)
        #expect(value.cursorY == 0.25)
    }

    @Test("screen share state and control requests round trip")
    func shareStateRoundTrip() throws {
        let state = ScreenShareStatePayload(sessionID: UUID(), status: .active, controlGranted: true,
                                            displays: [ScreenShareDisplay(id: 1, name: "Built-in", width: 1512, height: 982)],
                                            activeDisplayID: 1)
        guard case .screenShareState(let value) = try roundTrip(.screenShareState(state)).decoded else {
            Issue.record("Expected screen_share_state")
            return
        }
        #expect(value == state)

        let request = ScreenShareRequestPayload(action: .requestControl, sessionID: state.sessionID)
        guard case .screenShareRequest(let decodedRequest) = try roundTrip(.screenShareRequest(request)).decoded else {
            Issue.record("Expected screen_share_request")
            return
        }
        #expect(decodedRequest.action == .requestControl)
    }

    @Test("remote input is validated before it reaches the Mac")
    func remoteInputValidation() throws {
        let session = UUID()
        #expect(RemoteInputPayload(sessionID: session, seq: 1, kind: .click, x: 0.2, y: 0.9).isWellFormed)
        #expect(!RemoteInputPayload(sessionID: session, seq: 1, kind: .click, x: 1.2, y: 0.9).isWellFormed)
        #expect(!RemoteInputPayload(sessionID: session, seq: 1, kind: .click, x: .nan, y: 0.9).isWellFormed)
        #expect(!RemoteInputPayload(sessionID: session, seq: 1, kind: .drag, x: 0.1, y: 0.1).isWellFormed)
        #expect(RemoteInputPayload(sessionID: session, seq: 1, kind: .scroll, deltaY: -120).isWellFormed)
        #expect(!RemoteInputPayload(sessionID: session, seq: 1, kind: .scroll, deltaY: 90_000).isWellFormed)
        #expect(RemoteInputPayload(sessionID: session, seq: 1, kind: .key, key: "cmd+space").isWellFormed)
        #expect(!RemoteInputPayload(sessionID: session, seq: 1, kind: .key, key: "cmd+banana").isWellFormed)
        #expect(!RemoteInputPayload(sessionID: session, seq: 1, kind: .text,
                                    text: String(repeating: "a", count: RemoteInputPayload.textLimit + 1)).isWellFormed)

        let input = RemoteInputPayload(sessionID: session, seq: 9, kind: .text, displayID: 2, text: "hello")
        guard case .remoteInput(let value) = try roundTrip(.remoteInput(input)).decoded else {
            Issue.record("Expected remote_input")
            return
        }
        #expect(value.text == "hello")
        #expect(value.seq == 9)
        #expect(value.displayID == 2)
        let legacy = Data(#"{"sessionID":"\#(session.uuidString)","seq":1,"kind":"key","key":"return"}"#.utf8)
        #expect(try JSONDecoder().decode(RemoteInputPayload.self, from: legacy).displayID == nil)
    }

    @Test("payload log names match their wire types")
    func logNames() {
        let session = UUID()
        #expect(Payload.screenFrameAck(ScreenFrameAckPayload(sessionID: session, seq: 1)).logName == "screen_frame_ack")
        #expect(Payload.agentResult(AgentResultPayload(clientRequestID: session, ok: true)).logName == "agent_result")
    }
}
