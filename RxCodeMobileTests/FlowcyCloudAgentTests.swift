import Foundation
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class FlowcyCloudAgentTests: XCTestCase {
    func testAttachmentOnlyMessageUploadsBeforePostingAndRetriesWithSameID() async throws {
        let transport = TestCloudAgentTransport()
        await transport.rejectNextPost()
        let state = makeState(transport)
        state.restore(accountID: "owner")
        let file = try MobileAgentAttachmentDraft.File(name: "notes.txt", data: Data("Notes".utf8))

        XCTAssertFalse(state.sendCloudMessage("    ", in: "chat"))
        XCTAssertTrue(state.sendCloudMessage("    ", files: [file], in: "chat"))
        let first = try XCTUnwrap(state.cloudSendTasks["chat"]?.task)
        await first.value
        let failed = try XCTUnwrap(state.pendingCloudSends["chat"])
        guard case .failed = failed.phase else { return XCTFail("Expected failed send") }
        XCTAssertEqual(failed.uploadedAttachmentIDs, ["attachment"])
        XCTAssertEqual(failed.mobileTranscriptMessage.blocks.count, 0)
        XCTAssertEqual(failed.mobileTranscriptMessage.attachmentPaths.map(\.name), ["notes.txt"])

        state.retryCloudMessage(in: "chat")
        let retry = try XCTUnwrap(state.cloudSendTasks["chat"]?.task)
        await retry.value

        let operations = await transport.operations
        XCTAssertEqual(operations, [
            .upload(conversation: "chat", filename: "notes.txt"),
            .post(conversation: "chat", text: "", attachments: ["attachment"], id: failed.clientMessageID),
            .post(conversation: "chat", text: "", attachments: ["attachment"], id: failed.clientMessageID),
        ])
        XCTAssertNil(state.pendingCloudSends["chat"])
        let received = try XCTUnwrap(state.cloudMessages["chat"]?.first)
        XCTAssertTrue(received.hasVisibleCloudContent)
        XCTAssertTrue(received.mobileTranscriptMessage.blocks.isEmpty)
        XCTAssertEqual(received.mobileTranscriptMessage.attachmentPaths.map(\.name), ["notes.txt"])
        XCTAssertEqual(received.mobileTranscriptMessage.id, failed.id)
        XCTAssertNil(state.lastReceivedSeq["chat"], "The HTTP send response cannot advance the stream cursor.")
    }

    func testEarlierChatsAreScopedToRestoredNonemptyTranscriptsAndReadOnly() throws {
        struct Legacy: Encodable {
            let messages: [FlowcyChatMessage]
            let history: [JSONValue] = []
        }
        struct Store: Encodable {
            let version = 2
            let activeConversationID: UUID
            let conversations: [FlowcyConversation]
        }
        let root = try makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let v1 = FlowcyChatMessage(role: "user", text: "Saved before groups")
        try save(Legacy(messages: [v1]), for: "v1", in: root)
        let v2 = FlowcyChatMessage(role: "assistant", text: "Saved in an unattributed chat")
        let conversation = FlowcyConversation(messages: [v2])
        let placeholder = FlowcyConversation()
        try save(Store(activeConversationID: placeholder.id, conversations: [placeholder, conversation]), for: "v2", in: root)
        try save(Legacy(messages: []), for: "empty-v1", in: root)

        let state = makeState(TestCloudAgentTransport(), storage: root)
        state.restore(accountID: "v1")
        let first = try XCTUnwrap(state.earlierChats.first)
        XCTAssertEqual(first.id, FlowcyConversation.migratedID(forAccount: "v1"))
        XCTAssertEqual(first.messages, [v1])
        XCTAssertThrowsError(try state.deleteMessage(v1.id, in: first.id))
        state.deleteConversation(first.id)
        XCTAssertEqual(state.earlierChat(id: first.id)?.messages, [v1])

        state.restore(accountID: "v2")
        XCTAssertEqual(state.earlierChats.map(\.id), [conversation.id])
        XCTAssertNil(state.earlierChat(id: first.id))
        XCTAssertNil(state.earlierChat(id: placeholder.id))
        XCTAssertThrowsError(try state.deleteMessage(v2.id, in: conversation.id))

        state.restore(accountID: "empty-v1")
        XCTAssertTrue(state.earlierChats.isEmpty)
        state.restore(accountID: "new-account")
        XCTAssertTrue(state.earlierChats.isEmpty)
        state.restore(accountID: nil)
        XCTAssertTrue(state.earlierChats.isEmpty)
    }

    #if DEBUG
    func testLivePoseOverridesTypingInTheConversationHeader() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudUITestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://cloud-ui.test")!, session: session) { _ in "test" }
        let contact = try JSONDecoder().decode(CloudAgentContact.self, from: Data("""
            {"id":"nova","name":"Nova","slug":"nova","instructions":"","status":"active","initials":"N",
             "tag":"Cloud","avatarStatus":"ready","avatarSticker":{"poses":{
             "working":{"sheetUrl":"/avatar?key=cat","columns":6,"rows":8,"rowIndex":1,"frameCount":6,"frameDurationMs":160},
             "custom-review":{"sheetUrl":"/avatar?key=cat","columns":6,"rows":8,"rowIndex":2,"frameCount":6,"frameDurationMs":160}}}}
            """.utf8))
        let avatar = contact.managedAgent(api: api, livePose: "custom-review").avatar
        guard case .atlas(_, _, _, let row, _, _) = try await avatar.asset(for: .working) else {
            return XCTFail("Missing live pose animation")
        }
        XCTAssertEqual(row, 2)

        let chat = try JSONDecoder().decode(CloudConversation.self, from: Data("""
            {"id":"direct-nova","kind":"direct","lastSeq":1,"lastReadSeq":1,"maxExchangeTurns":3,
             "createdAt":"","updatedAt":"","members":[{"memberType":"agent","memberId":"nova",
             "memberKey":"agent:nova","role":"member","name":"Nova"}]}
            """.utf8))
        let state = FlowcyAgentState()
        state.cloudTransport = api
        state.cloudContacts = [contact]
        state.activeCloudConversationID = chat.id
        state.cloudConnection = .connected
        state.cloudMessages[chat.id] = [CloudMessage(id: "q", conversationId: chat.id, seq: 1, senderType: "user",
            senderId: "owner", senderName: "You", text: "Can you review the release notes?", createdAt: "2026-12-12T09:00:00Z")]
        state.cloudTypingConversations.insert(chat.id)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            FlowcyCloudChatView(conversation: chat)
        }.environment(state).environment(MobileCloudState()))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for pose in ["working", "custom-review"] {
            state.cloudAgentPoses = [contact.id: pose]
            try await Task.sleep(for: .milliseconds(600))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "iPhone Flowcy \(pose)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
    #endif

    func testPosesBelongOnlyToTheCurrentSubscription() async throws {
        let transport = TestCloudAgentTransport()
        let state = makeState(transport)
        state.restore(accountID: "owner")
        state.subscribeCloudConversation("group")
        try await waitUntil { await transport.activeSubscriptionCount == 1 }
        let active = ["nova": "thinking", "echo": "custom-reading"]
        await transport.emit(.agentPoses(active))
        try await waitUntil { state.cloudAgentPoses == active }
        XCTAssertNil(state.lastReceivedSeq["group"])
        await transport.emit(.reconnecting("offline"))
        try await waitUntil { state.cloudAgentPoses.isEmpty }
        await transport.emit(.agentPoses(active))
        try await waitUntil { state.cloudAgentPoses == active }
        state.subscribeCloudConversation("direct")
        XCTAssertTrue(state.cloudAgentPoses.isEmpty)
        state.unsubscribeCloudConversation()
    }

    func testSignOutAndAccountSwitchCancelSubscriptionsAndDropPendingSends() async throws {
        let firstTransport = TestCloudAgentTransport()
        let secondTransport = TestCloudAgentTransport()
        let state = FlowcyAgentState(cloudTransport: { $0 == "first" ? firstTransport : secondTransport })

        state.restore(accountID: "first")
        state.subscribeCloudConversation("shared-id")
        try await waitUntil { await firstTransport.activeSubscriptionCount == 1 }
        await firstTransport.emit(.messages([firstTransport.message(seq: 1)], lastReceivedSeq: 1))
        try await waitUntil { state.lastReceivedSeq["shared-id"] == 1 }
        state.unsubscribeCloudConversation("shared-id")
        try await waitUntil { await firstTransport.activeSubscriptionCount == 0 }
        state.subscribeCloudConversation("shared-id")
        try await waitUntil { await firstTransport.activeSubscriptionCount == 1 }
        let firstCursors = await firstTransport.subscribedCursors
        XCTAssertEqual(firstCursors, [0, 1])

        await firstTransport.pausePosts()
        XCTAssertTrue(state.sendCloudMessage("Private to the first account", in: "shared-id"))
        try await waitUntil { await firstTransport.hasHeldPost }
        let send = try XCTUnwrap(state.cloudSendTasks["shared-id"]?.task)
        state.restore(accountID: "second")

        XCTAssertTrue(send.isCancelled)
        XCTAssertTrue(state.pendingCloudSends.isEmpty)
        XCTAssertTrue(state.cloudMessages.isEmpty)
        XCTAssertTrue(state.lastReceivedSeq.isEmpty)
        XCTAssertNil(state.activeCloudConversationID)
        try await waitUntil { await firstTransport.activeSubscriptionCount == 0 }
        await firstTransport.resumePost()
        await send.value
        XCTAssertTrue(state.cloudMessages.isEmpty, "A late HTTP result must not populate the new account.")

        state.subscribeCloudConversation("shared-id")
        try await waitUntil { await secondTransport.activeSubscriptionCount == 1 }
        let secondCursors = await secondTransport.subscribedCursors
        XCTAssertEqual(secondCursors, [0])
        state.restore(accountID: nil)
        try await waitUntil { await secondTransport.activeSubscriptionCount == 0 }
        XCTAssertNil(state.activeAccountID)
        XCTAssertNil(state.activeCloudConversationID)
        XCTAssertTrue(state.pendingCloudSends.isEmpty)
        XCTAssertTrue(state.lastReceivedSeq.isEmpty)
    }

    private func makeState(_ transport: TestCloudAgentTransport, storage: URL? = nil) -> FlowcyAgentState {
        FlowcyAgentState(storageDirectory: storage, cloudTransport: { _ in transport })
    }

    private func makeStorageDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flowcy-cloud-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func save(_ value: some Encodable, for account: String, in directory: URL) throws {
        let filename = Data(account.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".json"
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(filename))
    }

    private func waitUntil(_ predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor TestCloudAgentTransport: FlowcyCloudTransport {
    enum Operation: Equatable {
        case upload(conversation: String?, filename: String)
        case post(conversation: String, text: String, attachments: [String], id: String)
    }

    private(set) var operations: [Operation] = []
    private(set) var subscribedCursors: [Int] = []
    private var subscriptions: [UUID: AsyncStream<CloudConversationEvent>.Continuation] = [:]
    private var rejectPost = false
    private var holdPosts = false
    private var heldPost: CheckedContinuation<Void, Never>?

    var activeSubscriptionCount: Int { subscriptions.count }
    var hasHeldPost: Bool { heldPost != nil }

    func rejectNextPost() { rejectPost = true }
    func pausePosts() { holdPosts = true }
    func resumePost() {
        holdPosts = false
        heldPost?.resume()
        heldPost = nil
    }

    func emit(_ event: CloudConversationEvent) {
        for continuation in subscriptions.values { continuation.yield(event) }
    }

    private func register(_ continuation: AsyncStream<CloudConversationEvent>.Continuation,
                          id: UUID, afterSeq: Int) {
        subscriptions[id] = continuation
        subscribedCursors.append(afterSeq)
    }

    private func unregister(_ id: UUID) {
        subscriptions.removeValue(forKey: id)
    }

    nonisolated func events(conversationId: String, afterSeq: Int) -> AsyncStream<CloudConversationEvent> {
        AsyncStream { continuation in
            let id = UUID()
            let register = Task { await self.register(continuation, id: id, afterSeq: afterSeq) }
            continuation.onTermination = { _ in
                Task {
                    await register.value
                    await self.unregister(id)
                }
            }
        }
    }

    func uploadAttachment(conversationId: String?, filename: String, contentType: String,
                          data: Data) async throws -> CloudMessageAttachment {
        operations.append(.upload(conversation: conversationId, filename: filename))
        return CloudMessageAttachment(id: "attachment", filename: filename, contentType: contentType, sizeBytes: data.count)
    }

    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String) async throws -> CloudMessage {
        operations.append(.post(conversation: conversationId, text: text, attachments: attachmentIds, id: clientMessageId))
        if rejectPost {
            rejectPost = false
            throw URLError(.networkConnectionLost)
        }
        if holdPosts {
            await withCheckedContinuation { heldPost = $0 }
        }
        return CloudMessage(
            id: "message", conversationId: conversationId, seq: 1, senderType: "user", senderId: "owner",
            senderName: "Owner", clientMessageId: clientMessageId, text: text,
            attachments: attachmentIds.map {
                CloudMessageAttachment(id: $0, filename: "notes.txt", contentType: "text/plain", sizeBytes: 5)
            }, createdAt: "2026-12-11T12:00:00Z"
        )
    }

    nonisolated func message(seq: Int) -> CloudMessage {
        CloudMessage(id: "hello", conversationId: "shared-id", seq: seq, senderType: "agent",
                     senderId: "agent", senderName: "Agent", text: "Hello", createdAt: "2026-12-11T12:00:00Z")
    }

    func contacts() async throws -> CloudContactsPayload { throw URLError(.unsupportedURL) }
    func models() async throws -> [CloudAgentModelOption] { [] }
    func createAgent(name: String, bio: String?, instructions: String, modelId: String?,
                     avatarPrompt: String?, generateAvatar: Bool?) async throws -> CloudAgentContact {
        throw URLError(.unsupportedURL)
    }
    func createGroup(title: String, agentIds: [String], maxExchangeTurns: Int?) async throws -> CloudConversation {
        throw URLError(.unsupportedURL)
    }
    func direct(agentId: String) async throws -> CloudConversation { throw URLError(.unsupportedURL) }
    func generateAvatar(agentId: String, prompt: String?) async throws -> CloudAgentContact { throw URLError(.unsupportedURL) }
    func avatar(for agent: CloudAgentContact) async throws -> Data { Data() }
    func downloadAttachment(id: String) async throws -> Data { Data() }
    func markRead(conversationId: String, lastReadSeq: Int) async throws {}
    func stop(conversationId: String) async throws {}
}
