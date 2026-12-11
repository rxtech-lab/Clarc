import Foundation
import Testing
@testable import RxCodeCore

@Suite("Cloud Agent Cache")
struct CloudAgentCacheTests {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudAgentCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func cachesDirectoryAndConversationsIsolatedByAccount() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = CloudAgentCache(rootURL: root)

        let contact = try JSONDecoder().decode(CloudAgentContact.self, from: Data("""
            {
              "id": "agent-1", "userId": "user-a", "name": "Nova", "slug": "nova",
              "bio": "Researcher", "instructions": "Be concise", "modelId": "gpt-5",
              "status": "active", "tag": "Cloud", "initials": "NO", "avatarStatus": "none",
              "directConversationId": "conv-1"
            }
            """.utf8))
        let payload = CloudContactsPayload(contacts: [contact], groups: [], directConversations: [])
        await cache.saveDirectory(payload, accountID: "user-a")

        let loadedA = await cache.loadDirectory(accountID: "user-a")
        let loadedB = await cache.loadDirectory(accountID: "user-b")
        #expect(loadedA?.contacts.map(\.id) == ["agent-1"])
        #expect(loadedB == nil)

        let msg = CloudMessage(
            id: "msg-1",
            conversationId: "conv-1",
            seq: 1,
            senderType: "user",
            senderId: "user-a",
            senderName: "You",
            text: "Hello Nova",
            createdAt: "2026-12-12T00:00:00Z"
        )
        let convo = CloudCachedConversation(messages: [msg], lastReceivedSeq: 1, lastReadSeq: 1)
        await cache.saveConversation(convo, accountID: "user-a", conversationId: "conv-1")

        let loadedConvo = await cache.loadConversation(accountID: "user-a", conversationId: "conv-1")
        #expect(loadedConvo?.messages.map(\.text) == ["Hello Nova"])
        #expect(loadedConvo?.lastReceivedSeq == 1)

        await cache.removeConversation(accountID: "user-a", conversationId: "conv-1")
        #expect(await cache.loadConversation(accountID: "user-a", conversationId: "conv-1") == nil)
    }

    @Test func cachesAvatarsAndAttachmentsOnDisk() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = CloudAgentCache(rootURL: root)

        let avatarBytes = Data([0x89, 0x50, 0x4E, 0x47])
        await cache.saveAvatarData(avatarBytes, accountID: "user-a", agentId: "agent-1", revision: "v1")
        #expect(await cache.avatarData(accountID: "user-a", agentId: "agent-1", revision: "v1") == avatarBytes)
        #expect(await cache.avatarData(accountID: "user-a", agentId: "agent-1", revision: "v2") == nil)

        let fileBytes = Data("hello world".utf8)
        let savedURL = await cache.saveAttachmentData(fileBytes, accountID: "user-a", attachmentId: "att-1", filename: "../report.pdf")
        let url = try #require(savedURL)
        #expect(url.lastPathComponent == "report.pdf")
        #expect(cache.existingAttachmentFileURL(accountID: "user-a", attachmentId: "att-1", filename: "../report.pdf") == url)
        #expect(try Data(contentsOf: url) == fileBytes)
    }
}
