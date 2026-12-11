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

    func setAccount(_ id: String?, api: CloudAgentClient?) {
        guard accountID != id else { return }
        accountID = id
        contacts = []
        groups = []
        directConversations = []
        error = nil
        status = nil
        hasLoaded = false
        refreshID = nil
        self.api = id == nil ? nil : api
    }

    func refresh() async {
        guard let api else { return }
        let id = UUID()
        refreshID = id
        do {
            let result = try await api.contacts()
            guard !Task.isCancelled, refreshID == id else { return }
            contacts = result.contacts
            groups = result.groups
            directConversations = result.directConversations
            error = nil
            hasLoaded = true
        } catch {
            guard !Task.isCancelled, refreshID == id else { return }
            self.error = error.localizedDescription
            hasLoaded = true
        }
    }

    func directConversation(for contact: CloudAgentContact) async throws -> CloudConversation? {
        guard let api, let accountID, status == nil else { return nil }
        if let conversation = directConversations.first(where: {
            $0.id == contact.directConversationId || $0.members.contains { $0.memberType == "agent" && $0.memberId == contact.id }
        }) {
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
    }

    func removeConversation(_ id: String) {
        refreshID = nil
        groups.removeAll { $0.id == id }
        directConversations.removeAll { $0.id == id }
    }
}
