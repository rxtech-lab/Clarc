import Foundation
import RxCodeCore
import SwiftData

extension ThreadStore {
    typealias AgentMessageDeletions = [UUID: Set<String>]

    func deleteAgentBubble(_ deletion: AgentMessageDeletion, sessionID: String) throws {
        guard let row = fetch(id: sessionID) else {
            throw AgentHubError.sendFailed(String(localized: "This Agent conversation is unavailable."))
        }
        var deletions = Self.decodeAgentMessageDeletions(row.agentMessageDeletionsData)
        guard deletions[deletion.messageID, default: []].insert(deletion.key).inserted else { return }
        let data = try JSONEncoder().encode(deletions)
        try context.transaction { row.agentMessageDeletionsData = data }
    }

    nonisolated static func decodeAgentMessageDeletions(_ data: Data?) -> AgentMessageDeletions {
        guard let data else { return [:] }
        return (try? JSONDecoder().decode(AgentMessageDeletions.self, from: data)) ?? [:]
    }

    func sentAgentPhoto(id: UUID, sessionID: String) -> ChatMessage? {
        Self.decodeAgentPhotos(fetch(id: sessionID)?.agentPhotoMessagesData).first { $0.id == id }
    }

    /// Save before publishing to devices so retries still find the photo after a crash.
    func persistAgentPhoto(_ photo: ChatMessage, sessionID: String) throws {
        guard let row = fetch(id: sessionID) else {
            throw IDEToolError.handlerFailed("The Agent conversation is no longer available.")
        }
        var messages = Self.decodeAgentPhotos(row.agentPhotoMessagesData)
        guard !messages.contains(where: { $0.id == photo.id }) else { return }
        messages.append(photo)
        let data = try JSONEncoder().encode(messages)
        try context.transaction { row.agentPhotoMessagesData = data }
    }

    nonisolated static func decodeAgentPhotos(_ data: Data?) -> [ChatMessage] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode([ChatMessage].self, from: data)) ?? []
    }
}

extension ThreadStoreReader {
    func agentMessageDeletions(sessionID: String) async -> ThreadStore.AgentMessageDeletions {
        await read { context in
            var query = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.id == sessionID })
            query.fetchLimit = 1
            let row = try? context.fetch(query).first
            return ThreadStore.decodeAgentMessageDeletions(row?.agentMessageDeletionsData)
        }
    }

    func agentPhotoMessages(sessionID: String) async -> [ChatMessage] {
        await read { context in
            var query = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.id == sessionID })
            query.fetchLimit = 1
            let row = try? context.fetch(query).first
            return ThreadStore.decodeAgentPhotos(row?.agentPhotoMessagesData)
        }
    }
}
