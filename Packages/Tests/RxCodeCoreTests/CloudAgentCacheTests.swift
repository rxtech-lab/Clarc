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

    @Test func sharesDecodedImagesAndPersistsOnlySuccessfulDownloads() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = CloudAgentCache(rootURL: root)
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        actor Downloads {
            var count = 0
            func record() { count += 1 }
        }
        let downloads = Downloads()
        let fetch: @Sendable () async throws -> Data = {
            await downloads.record()
            try await Task.sleep(for: .milliseconds(20))
            return png
        }
        await #expect(throws: CloudAgentClientError.invalidResponse) {
            _ = try await cache.avatarImage(accountID: "a", agentId: "1", revision: "v1") { Data() }
        }
        #expect(await cache.avatarData(accountID: "a", agentId: "1", revision: "v1") == nil)
        async let first = cache.avatarImage(accountID: "a", agentId: "1", revision: "v1", download: fetch)
        async let second = cache.avatarImage(accountID: "a", agentId: "1", revision: "v1", download: fetch)
        let (a, b) = try await (first, second)
        #expect(a === b)
        let reused = try await cache.avatarImage(accountID: "a", agentId: "1", revision: "v1", download: fetch)
        #expect(a === reused)
        let reopened = CloudAgentCache(rootURL: root)
        _ = try await reopened.avatarImage(accountID: "a", agentId: "1", revision: "v1", download: fetch)
        #expect(await downloads.count == 1)

        _ = try await cache.avatarImage(accountID: "b", agentId: "1", revision: "v1", download: fetch)
        _ = try await cache.avatarImage(accountID: "a", agentId: "1", revision: "v2", download: fetch)
        await cache.clearAccount("a")
        _ = try await cache.avatarImage(accountID: "a", agentId: "1", revision: "v1", download: fetch)
        #expect(await downloads.count == 4)
    }

    @Test func avatarKeysTrackArtworkAndIgnoreRotatingSignatures() throws {
        func contact(_ signature: String, version: String = "1") throws -> CloudAgentContact {
            try JSONDecoder().decode(CloudAgentContact.self, from: Data("""
                {"id":"agent","name":"Nova","slug":"nova","instructions":"","status":"active",
                 "tag":"Cloud","initials":"N","avatarStatus":"ready","avatarUpdatedAt":"\(version)",
                 "updatedAt":"\(signature)","avatarUrl":"https://example.com/n.png?X-Amz-Signature=\(signature)"}
                """.utf8))
        }
        func sprite(_ key: String, row: Int) -> CloudStickerSprite {
            CloudStickerSprite(sheetUrl: "/avatar?key=\(key)", columns: 2, rows: 2, rowIndex: row,
                               frameCount: 2, frameDurationMs: 100)
        }
        let nova = try contact("first")
        let renewed = try contact("second")
        let replaced = try contact("first", version: "2")
        #expect(nova.avatarRevision() == renewed.avatarRevision())
        #expect(nova.avatarRevision() != replaced.avatarRevision())
        let sheet = nova.avatarRevision(sprite: sprite("one", row: 0))
        #expect(sheet == nova.avatarRevision(sprite: sprite("one", row: 1)))
        #expect(sheet != nova.avatarRevision(sprite: sprite("two", row: 0)))
    }
}
