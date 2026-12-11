import Foundation
import RxAuthSwift
import RxCodeCore
import UniformTypeIdentifiers

nonisolated protocol FlowcyCloudTransport: Sendable {
    func contacts() async throws -> CloudContactsPayload
    func models() async throws -> [CloudAgentModelOption]
    func createAgent(name: String, bio: String?, instructions: String, modelId: String?,
                     avatarPrompt: String?, generateAvatar: Bool?) async throws -> CloudAgentContact
    func createGroup(title: String, agentIds: [String], maxExchangeTurns: Int?) async throws -> CloudConversation
    func direct(agentId: String) async throws -> CloudConversation
    func generateAvatar(agentId: String, prompt: String?) async throws -> CloudAgentContact
    func avatar(for agent: CloudAgentContact) async throws -> Data
    func uploadAttachment(conversationId: String?, filename: String, contentType: String,
                          data: Data) async throws -> CloudMessageAttachment
    func downloadAttachment(id: String) async throws -> Data
    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String) async throws -> CloudMessage
    func markRead(conversationId: String, lastReadSeq: Int) async throws
    func stop(conversationId: String) async throws
    func events(conversationId: String, afterSeq: Int) -> AsyncStream<CloudConversationEvent>
}

extension CloudAgentClient: FlowcyCloudTransport {}

enum FlowcyCloudConnection: Equatable {
    case idle, connecting, connected, reconnecting, revoked
}

struct FlowcyCloudSendTask {
    let id: UUID
    let task: Task<Void, Never>
}

struct FlowcyCloudPendingSend: Identifiable {
    enum Phase: Equatable {
        case uploading
        case sending
        case failed(String)
    }

    let id = UUID()
    let text: String
    let files: [MobileAgentAttachmentDraft.File]
    let mentionedAgentIDs: [String]
    var uploadedAttachmentIDs: [String] = []
    var phase: Phase

    var clientMessageID: String { id.uuidString }
}

extension FlowcyAgentState {
    static func accountCloudTransport(_ accountID: String) -> any FlowcyCloudTransport {
        #if DEBUG
        if accountID == CloudUITestProtocol.userID, ProcessInfo.processInfo.arguments.contains("-uitest-cloud") {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CloudUITestProtocol.self]
            return CloudAgentClient(
                baseURL: URL(string: "https://cloud-ui.test")!,
                session: URLSession(configuration: configuration),
                token: { _ in "ui-test" }
            )
        }
        #endif
        return CloudAgentClient(token: { @MainActor refresh in
            guard !Task.isCancelled, RxAuthService.shared.user?.id == accountID else { return nil }
            let token = await RxAuthService.shared.accessToken(forceRefresh: refresh)
            guard !Task.isCancelled, RxAuthService.shared.user?.id == accountID else { return nil }
            return token
        })
    }

    func resetCloudState(for accountID: String?) {
        cloudSession = UUID()
        cloudDirectoryRequest = UUID()
        unsubscribeCloudConversation()
        for send in cloudSendTasks.values { send.task.cancel() }
        cloudSendTasks.removeAll()
        pendingCloudSends.removeAll()
        cloudMessages.removeAll()
        lastReceivedSeq.removeAll()
        cloudStoppedConversations.removeAll()
        cloudContacts.removeAll()
        cloudGroups.removeAll()
        cloudDirectConversations.removeAll()
        cloudDirectoryLoading = false
        cloudDirectoryError = nil
        cloudTransport = accountID.map(makeCloudTransport)
    }

    func loadCloudDirectory() async {
        guard let cloudTransport else { return }
        let requestID = UUID()
        let session = cloudSession
        cloudDirectoryRequest = requestID
        cloudDirectoryLoading = true
        cloudDirectoryError = nil
        defer { if cloudDirectoryRequest == requestID { cloudDirectoryLoading = false } }
        do {
            let directory = try await cloudTransport.contacts()
            try Task.checkCancellation()
            guard cloudSession == session, cloudDirectoryRequest == requestID else { return }
            cloudContacts = directory.contacts
            cloudGroups = directory.groups
            cloudDirectConversations = directory.directConversations
        } catch {
            guard cloudSession == session, cloudDirectoryRequest == requestID, !Task.isCancelled else { return }
            cloudDirectoryError = error.localizedDescription
        }
    }

    func cloudModels() async throws -> [CloudAgentModelOption] {
        try await performCloudAction { try await $0.models() }
    }

    func createCloudAgent(name: String, bio: String?, instructions: String, modelID: String?,
                          avatarPrompt: String?, generateAvatar: Bool) async throws {
        let contact = try await performCloudAction {
            try await $0.createAgent(name: name, bio: bio, instructions: instructions, modelId: modelID,
                                     avatarPrompt: avatarPrompt, generateAvatar: generateAvatar)
        }
        updateCloudContact(contact)
    }

    func createCloudGroup(title: String, agentIDs: [String], maxExchangeTurns: Int) async throws -> CloudConversation {
        let group = try await performCloudAction {
            try await $0.createGroup(title: title, agentIds: agentIDs, maxExchangeTurns: maxExchangeTurns)
        }
        invalidateDirectoryRead()
        cloudGroups.insert(group, at: 0)
        return group
    }

    func openCloudContact(_ contact: CloudAgentContact) async throws -> CloudConversation {
        if let conversation = cloudDirectConversations.first(where: { $0.id == contact.directConversationId }) {
            return conversation
        }
        let conversation = try await performCloudAction { try await $0.direct(agentId: contact.id) }
        invalidateDirectoryRead()
        cloudDirectConversations.removeAll { $0.id == conversation.id }
        cloudDirectConversations.append(conversation)
        return conversation
    }

    func retryCloudAvatar(for contact: CloudAgentContact) async throws {
        let updated = try await performCloudAction {
            try await $0.generateAvatar(agentId: contact.id, prompt: contact.avatarPrompt)
        }
        updateCloudContact(updated)
    }

    func cloudAvatar(for contact: CloudAgentContact) async throws -> Data {
        try await performCloudAction { try await $0.avatar(for: contact) }
    }

    func downloadCloudAttachment(_ attachment: CloudMessageAttachment) async throws -> URL {
        let data = try await performCloudAction { try await $0.downloadAttachment(id: attachment.id) }
        let session = cloudSession
        let url = try await Task.detached {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CloudAgentDownloads", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = (attachment.filename as NSString).lastPathComponent
            let file = directory.appendingPathComponent(name.isEmpty || name == "." || name == ".." || name == "/" ? "Attachment" : name)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            return file
        }.value
        guard cloudSession == session, !Task.isCancelled else {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            throw CancellationError()
        }
        return url
    }

    private func performCloudAction<Result>(_ action: (any FlowcyCloudTransport) async throws -> Result) async throws -> Result {
        guard let cloudTransport else { throw FlowcyError.signIn }
        let session = cloudSession
        let result = try await action(cloudTransport)
        try Task.checkCancellation()
        guard cloudSession == session else { throw CancellationError() }
        return result
    }

    private func updateCloudContact(_ contact: CloudAgentContact) {
        invalidateDirectoryRead()
        if let index = cloudContacts.firstIndex(where: { $0.id == contact.id }) {
            cloudContacts[index] = contact
        } else {
            cloudContacts.append(contact)
        }
    }

    private func invalidateDirectoryRead() {
        cloudDirectoryRequest = UUID()
        cloudDirectoryLoading = false
    }

    func subscribeCloudConversation(_ id: String) {
        guard let cloudTransport, activeCloudConversationID != id else { return }
        unsubscribeCloudConversation()
        activeCloudConversationID = id
        cloudConnection = .connecting
        let subscriptionID = cloudSubscriptionID
        let session = cloudSession
        let cursor = lastReceivedSeq[id, default: 0]
        cloudSubscription = Task { [weak self] in
            for await event in cloudTransport.events(conversationId: id, afterSeq: cursor) {
                guard !Task.isCancelled, let self, self.cloudSession == session,
                      self.cloudSubscriptionID == subscriptionID else { return }
                switch event {
                case .messages(let messages, let lastSeq):
                    mergeCloudMessages(messages, in: id)
                    if let pending = pendingCloudSends[id],
                       messages.contains(where: { $0.conversationId == id && $0.clientMessageId == pending.clientMessageID }) {
                        pendingCloudSends.removeValue(forKey: id)
                        cloudSendTasks.removeValue(forKey: id)?.task.cancel()
                        MobileHaptics.connected()
                    }
                    lastReceivedSeq[id] = lastSeq
                    scheduleCloudRead(in: id)
                case .connected:
                    cloudConnection = .connected
                    scheduleCloudRead(in: id)
                case .reconnecting:
                    cloudConnection = .reconnecting
                case .stopped:
                    cloudStoppedConversations.insert(id)
                case .revoked:
                    cloudConnection = .revoked
                    cloudReadTask?.cancel()
                    cloudSendTasks.removeValue(forKey: id)?.task.cancel()
                    pendingCloudSends.removeValue(forKey: id)
                    cloudMessages.removeValue(forKey: id)
                    lastReceivedSeq.removeValue(forKey: id)
                    return
                }
            }
        }
    }

    func unsubscribeCloudConversation(_ id: String? = nil) {
        guard id == nil || id == activeCloudConversationID else { return }
        cloudSubscriptionID = UUID()
        cloudSubscription?.cancel()
        cloudSubscription = nil
        cloudReadTask?.cancel()
        cloudReadTask = nil
        activeCloudConversationID = nil
        cloudConnection = .idle
    }

    private func scheduleCloudRead(in id: String) {
        guard let cloudTransport, let sequence = lastReceivedSeq[id], sequence > 0 else { return }
        cloudReadTask?.cancel()
        cloudReadTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(250))
                try await cloudTransport.markRead(conversationId: id, lastReadSeq: sequence)
            } catch {
                // A later event or reconnect retries the current cursor.
            }
        }
    }

    func stopCloudExchange(conversationID: String) async throws {
        try await performCloudAction { try await $0.stop(conversationId: conversationID) }
        cloudStoppedConversations.insert(conversationID)
    }

    func sendCloudMessage(_ text: String, files: [MobileAgentAttachmentDraft.File] = [],
                          mentionedAgentIDs: [String] = [], in conversationID: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cloudTransport != nil, !text.isEmpty || !files.isEmpty,
              files.count <= 10, text.utf16.count <= 32_000,
              pendingCloudSends[conversationID] == nil,
              activeCloudConversationID != conversationID || cloudConnection != .revoked else { return false }
        cloudStoppedConversations.remove(conversationID)
        pendingCloudSends[conversationID] = FlowcyCloudPendingSend(
            text: text, files: files, mentionedAgentIDs: mentionedAgentIDs,
            phase: files.isEmpty ? .sending : .uploading
        )
        deliverCloudMessage(in: conversationID)
        return true
    }

    func retryCloudMessage(in conversationID: String) {
        guard case .failed? = pendingCloudSends[conversationID]?.phase else { return }
        deliverCloudMessage(in: conversationID)
    }

    func discardCloudMessage(in conversationID: String) {
        guard case .failed? = pendingCloudSends[conversationID]?.phase else { return }
        pendingCloudSends.removeValue(forKey: conversationID)
    }

    private func deliverCloudMessage(in id: String) {
        guard let cloudTransport, let pending = pendingCloudSends[id], cloudSendTasks[id] == nil else { return }
        let session = cloudSession
        let sendID = pending.id
        pendingCloudSends[id]?.phase = pending.uploadedAttachmentIDs.count < pending.files.count ? .uploading : .sending
        let flightID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if cloudSendTasks[id]?.id == flightID { cloudSendTasks.removeValue(forKey: id) } }
            do {
                var uploaded = pending.uploadedAttachmentIDs
                for file in pending.files.dropFirst(uploaded.count) {
                    let bytes = try await Task.detached { try Data(contentsOf: file.url, options: .mappedIfSafe) }.value
                    try Task.checkCancellation()
                    let ext = (file.name as NSString).pathExtension
                    let type = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
                    let attachment = try await cloudTransport.uploadAttachment(conversationId: id, filename: file.name,
                                                                                contentType: type, data: bytes)
                    guard isCurrentCloudSend(sendID, in: id, session: session) else { return }
                    uploaded.append(attachment.id)
                    pendingCloudSends[id]?.uploadedAttachmentIDs = uploaded
                }
                guard isCurrentCloudSend(sendID, in: id, session: session) else { return }
                pendingCloudSends[id]?.phase = .sending
                let message = try await cloudTransport.postMessage(
                    conversationId: id, text: pending.text, attachmentIds: uploaded,
                    mentionedAgentIds: pending.mentionedAgentIDs, clientMessageId: pending.clientMessageID
                )
                guard isCurrentCloudSend(sendID, in: id, session: session) else { return }
                mergeCloudMessages([message], in: id)
                pendingCloudSends.removeValue(forKey: id)
                MobileHaptics.connected()
            } catch {
                guard isCurrentCloudSend(sendID, in: id, session: session) else { return }
                pendingCloudSends[id]?.phase = .failed(error.localizedDescription)
                MobileHaptics.connectionError()
            }
        }
        cloudSendTasks[id] = FlowcyCloudSendTask(id: flightID, task: task)
    }

    private func isCurrentCloudSend(_ sendID: UUID, in id: String, session: UUID) -> Bool {
        !Task.isCancelled && cloudSession == session && pendingCloudSends[id]?.id == sendID
    }

    private func mergeCloudMessages(_ messages: [CloudMessage], in id: String) {
        let incoming = messages.filter { $0.conversationId == id }
        var bySeq = Dictionary(uniqueKeysWithValues: cloudMessages[id, default: []].map { ($0.seq, $0) })
        for message in incoming { bySeq[message.seq] = message }
        cloudMessages[id] = bySeq.values.sorted { $0.seq < $1.seq }
    }
}

extension FlowcyChatMessage {
    var isTranscriptVisible: Bool {
        role != "tool" && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(toolCalls ?? []).isEmpty)
    }
}
