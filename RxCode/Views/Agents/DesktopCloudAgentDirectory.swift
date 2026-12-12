import Foundation
import RxCodeCore
import SwiftUI

@Observable
final class DesktopCloudAgentDirectory {
    private(set) var accountID: String?
    private(set) var api: CloudAgentClient?
    private(set) var contacts: [CloudAgentContact] = []
    private(set) var groups: [CloudConversation] = []
    private(set) var directConversations: [CloudConversation] = []
    private(set) var error: String?
    private(set) var status: String?
    private(set) var hasLoaded = false

    private var refreshID: UUID?
    private var conversationCache: [String: CloudCachedConversation] = [:]
    private let cache: CloudAgentCache

    init(cache: CloudAgentCache = .shared) {
        self.cache = cache
    }

    func setAccount(_ id: String?, api: CloudAgentClient?) {
        guard accountID != id else { return }
        accountID = id
        contacts = []
        groups = []
        directConversations = []
        conversationCache = [:]
        error = nil
        status = nil
        hasLoaded = false
        refreshID = nil
        self.api = id == nil ? nil : api
        if let id {
            Task { await loadCachedDirectory(for: id) }
        }
    }

    func loadCachedDirectory(for id: String) async {
        guard let cached = await cache.loadDirectory(accountID: id),
              accountID == id, !hasLoaded else { return }
        contacts = cached.contacts
        groups = cached.groups
        directConversations = cached.directConversations
        hasLoaded = true
    }

    func refresh() async {
        guard let api, let account = accountID else { return }
        if !hasLoaded {
            await loadCachedDirectory(for: account)
        }
        let id = UUID()
        refreshID = id
        do {
            let result = try await api.contacts()
            guard !Task.isCancelled, refreshID == id, accountID == account else { return }
            contacts = result.contacts
            groups = result.groups
            directConversations = result.directConversations
            error = nil
            hasLoaded = true
            persistDirectory(accountID: account)
        } catch {
            guard !Task.isCancelled, refreshID == id, accountID == account else { return }
            // Keep cached contacts visible when offline instead of wiping them.
            if contacts.isEmpty && groups.isEmpty && directConversations.isEmpty {
                self.error = error.localizedDescription
            }
            hasLoaded = true
        }
    }

    func existingDirectConversation(for contact: CloudAgentContact) -> CloudConversation? {
        directConversations.first {
            $0.id == contact.directConversationId || $0.members.contains { $0.memberType == "agent" && $0.memberId == contact.id }
        }
    }

    func directConversation(for contact: CloudAgentContact) async throws -> CloudConversation? {
        guard let api, let accountID, status == nil else { return nil }
        if let conversation = existingDirectConversation(for: contact) {
            return conversation
        }
        status = String(localized: "Opening conversation…")
        defer { if self.accountID == accountID { status = nil } }
        let result = try await api.direct(agentId: contact.id)
        guard !Task.isCancelled, self.accountID == accountID else { return nil }
        replace(result)
        return result
    }

    func retryAvatar(for contact: CloudAgentContact) async throws {
        guard let api, let accountID, status == nil else { return }
        status = String(localized: "Generating portrait…")
        defer { if self.accountID == accountID { status = nil } }
        let updated = try await api.generateAvatar(agentId: contact.id, prompt: contact.avatarPrompt)
        guard !Task.isCancelled, self.accountID == accountID else { return }
        refreshID = nil
        if let index = contacts.firstIndex(where: { $0.id == updated.id }) {
            contacts[index] = updated
            persistDirectory(accountID: accountID)
        }
        await refresh()
    }

    func conversation(_ id: String) -> CloudConversation? {
        groups.first { $0.id == id } ?? directConversations.first { $0.id == id }
    }

    func replace(_ conversation: CloudConversation) {
        refreshID = nil
        if conversation.kind == "group" {
            if let index = groups.firstIndex(where: { $0.id == conversation.id }) {
                groups[index] = conversation
            } else {
                groups.insert(conversation, at: 0)
            }
        } else if let index = directConversations.firstIndex(where: { $0.id == conversation.id }) {
            directConversations[index] = conversation
        } else {
            directConversations.insert(conversation, at: 0)
        }
        if let accountID { persistDirectory(accountID: accountID) }
    }

    func removeConversation(_ id: String) {
        refreshID = nil
        groups.removeAll { $0.id == id }
        directConversations.removeAll { $0.id == id }
        conversationCache.removeValue(forKey: id)
        if let accountID {
            persistDirectory(accountID: accountID)
            let cache = self.cache
            Task { await cache.removeConversation(accountID: accountID, conversationId: id) }
        }
    }

    // MARK: - Conversation Message Cache

    func memoryCachedConversation(_ id: String) -> CloudCachedConversation? {
        conversationCache[id]
    }

    func hydrateConversation(_ id: String) async -> CloudCachedConversation? {
        if let memory = conversationCache[id] { return memory }
        guard let account = accountID else { return nil }
        guard let disk = await cache.loadConversation(accountID: account, conversationId: id),
              accountID == account else { return nil }
        if conversationCache[id] == nil {
            conversationCache[id] = disk
        }
        return conversationCache[id]
    }

    @discardableResult
    func mergeMessages(
        _ incoming: [CloudMessage],
        lastReceivedSeq: Int,
        in conversationID: String
    ) -> CloudCachedConversation {
        var entry = conversationCache[conversationID] ?? CloudCachedConversation()
        var bySeq = Dictionary(uniqueKeysWithValues: entry.messages.map { ($0.seq, $0) })
        for message in incoming where message.conversationId == conversationID {
            if message.isDeleted {
                bySeq.removeValue(forKey: message.seq)
            } else {
                bySeq[message.seq] = message.preservingRead(from: bySeq[message.seq])
            }
        }
        entry.messages = bySeq.values.sorted { $0.seq < $1.seq }
        entry.lastReceivedSeq = max(entry.lastReceivedSeq, lastReceivedSeq)
        entry.updatedAt = .now
        conversationCache[conversationID] = entry
        persistConversation(entry, conversationID: conversationID)
        return entry
    }

    @discardableResult
    func removeMessages(_ messageIDs: [String], in conversationID: String) -> CloudCachedConversation {
        let deleted = Set(messageIDs)
        var entry = conversationCache[conversationID] ?? CloudCachedConversation()
        guard !deleted.isEmpty else { return entry }
        entry.messages.removeAll { deleted.contains($0.id) }
        entry.updatedAt = .now
        conversationCache[conversationID] = entry
        persistConversation(entry, conversationID: conversationID)
        return entry
    }

    @discardableResult
    func clearMessages(upToSeq: Int, in conversationID: String) -> CloudCachedConversation {
        var entry = conversationCache[conversationID] ?? CloudCachedConversation()
        entry.messages.removeAll { $0.seq <= upToSeq }
        entry.lastReceivedSeq = max(entry.lastReceivedSeq, upToSeq)
        entry.updatedAt = .now
        conversationCache[conversationID] = entry
        persistConversation(entry, conversationID: conversationID)
        return entry
    }

    func recordLastReadSeq(_ seq: Int, in conversationID: String) {
        var entry = conversationCache[conversationID] ?? CloudCachedConversation()
        guard seq > entry.lastReadSeq else { return }
        entry.lastReadSeq = seq
        entry.updatedAt = .now
        conversationCache[conversationID] = entry
        persistConversation(entry, conversationID: conversationID)
    }

    // MARK: - Attachments Cache

    func existingAttachmentPath(for attachment: CloudMessageAttachment) -> String? {
        guard let accountID else { return nil }
        return cache.existingAttachmentFileURL(
            accountID: accountID,
            attachmentId: attachment.id,
            filename: attachment.filename
        )?.path
    }

    func downloadAndCacheAttachment(_ attachment: CloudMessageAttachment, api: CloudAgentClient) async throws -> URL {
        guard let account = accountID else { throw CloudAgentClientError.signInRequired }
        if let existing = await cache.cachedAttachmentURL(
            accountID: account,
            attachmentId: attachment.id,
            filename: attachment.filename
        ) {
            return existing
        }
        let data = try await api.downloadAttachment(id: attachment.id)
        if let saved = await cache.saveAttachmentData(
            data,
            accountID: account,
            attachmentId: attachment.id,
            filename: attachment.filename
        ) {
            return saved
        }
        let fallback = FileManager.default.temporaryDirectory
            .appendingPathComponent(attachment.id)
            .appendingPathExtension((attachment.filename as NSString).pathExtension)
        try data.write(to: fallback, options: .atomic)
        return fallback
    }

    // MARK: - Persistence Helpers

    private func persistDirectory(accountID: String) {
        let payload = CloudContactsPayload(
            contacts: contacts,
            groups: groups,
            directConversations: directConversations
        )
        let cache = self.cache
        Task { await cache.saveDirectory(payload, accountID: accountID) }
    }

    private func persistConversation(_ cached: CloudCachedConversation, conversationID: String) {
        guard let account = accountID else { return }
        let cache = self.cache
        Task { await cache.saveConversation(cached, accountID: account, conversationId: conversationID) }
    }
}
