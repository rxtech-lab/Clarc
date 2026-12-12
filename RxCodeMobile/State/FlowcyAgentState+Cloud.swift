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
    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String,
                     replyToMessageId: String?, metadata: [String: JSONValue]?) async throws -> CloudMessage
    func sendTapback(conversationId: String, reaction: String, message: String,
                     targetMessageId: String?, ownMessageId: String?, formattedText: String?,
                     clientMessageId: String) async throws -> CloudMessage
    func deleteMessage(conversationId: String, messageId: String) async throws
    @discardableResult
    func clearMessages(conversationId: String) async throws -> Int
    func markRead(conversationId: String, lastReadSeq: Int) async throws
    func stop(conversationId: String) async throws
    func events(conversationId: String, afterSeq: Int) -> AsyncStream<CloudConversationEvent>
}

extension FlowcyCloudTransport {
    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String,
                     replyToMessageId: String?, metadata: [String: JSONValue]?) async throws -> CloudMessage {
        try await postMessage(
            conversationId: conversationId, text: text, attachmentIds: attachmentIds,
            mentionedAgentIds: mentionedAgentIds, clientMessageId: clientMessageId
        )
    }

    func sendTapback(conversationId: String, reaction: String, message: String,
                     targetMessageId: String?, ownMessageId: String?, formattedText: String?,
                     clientMessageId: String) async throws -> CloudMessage {
        try await postMessage(
            conversationId: conversationId, text: formattedText ?? "[Tapback] \(reaction) “\(message)”",
            attachmentIds: [], mentionedAgentIds: [], clientMessageId: clientMessageId
        )
    }

    func deleteMessage(conversationId: String, messageId: String) async throws {}
    @discardableResult
    func clearMessages(conversationId: String) async throws -> Int { 0 }
}

extension CloudAgentClient: FlowcyCloudTransport {
    func createAgent(name: String, bio: String?, instructions: String, modelId: String?,
                     avatarPrompt: String?, generateAvatar: Bool?) async throws -> CloudAgentContact {
        try await createAgent(
            name: name, bio: bio, instructions: instructions, modelId: modelId,
            avatarPrompt: avatarPrompt, generateAvatar: generateAvatar, flowcyToolsEnabled: nil
        )
    }

    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String) async throws -> CloudMessage {
        try await postMessage(
            conversationId: conversationId, text: text, attachmentIds: attachmentIds,
            mentionedAgentIds: mentionedAgentIds, clientMessageId: clientMessageId,
            replyToMessageId: nil, metadata: nil
        )
    }
}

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
    var projects: [ProjectMentionSelection] = []
    let replyToMessageID: String?
    let replyQuote: String?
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
                accountID: accountID,
                token: { _ in "ui-test" }
            )
        }
        #endif
        return CloudAgentClient(accountID: accountID, token: { @MainActor refresh in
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
        cloudTypingConversations.removeAll()
        cloudContacts.removeAll()
        cloudGroups.removeAll()
        cloudDirectConversations.removeAll()
        cloudDirectoryLoading = false
        cloudDirectoryError = nil
        cloudTransport = accountID.map(makeCloudTransport)
        if let accountID {
            let session = cloudSession
            Task { [weak self] in
                guard let self else { return }
                await hydrateCloudDirectoryCache(accountID: accountID, session: session)
            }
        }
    }

    private func hydrateCloudDirectoryCache(accountID: String, session: UUID) async {
        guard let cached = await cloudCache.loadDirectory(accountID: accountID),
              cloudSession == session,
              cloudContacts.isEmpty && cloudGroups.isEmpty && cloudDirectConversations.isEmpty else { return }
        cloudContacts = cached.contacts
        cloudGroups = cached.groups
        cloudDirectConversations = cached.directConversations
    }

    func loadCloudDirectory() async {
        guard let cloudTransport else { return }
        let requestID = UUID()
        let session = cloudSession
        let account = activeAccountID
        if let account, cloudContacts.isEmpty && cloudGroups.isEmpty && cloudDirectConversations.isEmpty {
            await hydrateCloudDirectoryCache(accountID: account, session: session)
        }
        guard cloudSession == session, !Task.isCancelled else { return }
        cloudDirectoryRequest = requestID
        cloudDirectoryLoading = cloudContacts.isEmpty && cloudGroups.isEmpty && cloudDirectConversations.isEmpty
        cloudDirectoryError = nil
        defer { if cloudDirectoryRequest == requestID { cloudDirectoryLoading = false } }
        do {
            let directory = try await cloudTransport.contacts()
            try Task.checkCancellation()
            guard cloudSession == session, cloudDirectoryRequest == requestID else { return }
            cloudContacts = directory.contacts
            cloudGroups = directory.groups
            cloudDirectConversations = directory.directConversations
            if let account {
                let cache = cloudCache
                Task { await cache.saveDirectory(directory, accountID: account) }
            }
        } catch {
            guard cloudSession == session, cloudDirectoryRequest == requestID, !Task.isCancelled else { return }
            if cloudContacts.isEmpty && cloudGroups.isEmpty && cloudDirectConversations.isEmpty {
                cloudDirectoryError = error.localizedDescription
            }
        }
    }

    func cloudModels() async throws -> [CloudAgentModelOption] {
        try await performCloudAction { try await $0.models() }
    }

    func createCloudAgent(name: String, bio: String?, instructions: String, modelID: String?,
                          avatarPrompt: String?, generateAvatar: Bool) async throws -> CloudAgentContact {
        let contact = try await performCloudAction {
            try await $0.createAgent(name: name, bio: bio, instructions: instructions, modelId: modelID,
                                     avatarPrompt: avatarPrompt, generateAvatar: generateAvatar)
        }
        updateCloudContact(contact)
        return contact
    }

    func manageCloudAgent<T: Sendable>(_ action: (CloudAgentClient) async throws -> T) async throws -> T {
        try await performCloudAction {
            guard let client = $0 as? CloudAgentClient else { throw CloudAgentClientError.invalidResponse }
            return try await action(client)
        }
    }

    func editCloudAgent(_ contact: CloudAgentContact, name: String, bio: String?,
                        instructions: String, modelID: String?) async throws {
        guard cloudContacts.first(where: { $0.id == contact.id })?.capacities?.contains("editAgent") != false else {
            throw CloudAgentClientError.invalidResponse
        }
        let updated = try await manageCloudAgent {
            try await $0.updateAgent(agentId: contact.id, name: name, bio: bio, instructions: instructions, modelId: modelID)
        }
        updateCloudContact(updated)
    }

    func createCloudGroup(title: String, agentIDs: [String], maxExchangeTurns: Int) async throws -> CloudConversation {
        let session = cloudSession
        let group = try await performCloudAction {
            try await $0.createGroup(title: title, agentIds: agentIDs, maxExchangeTurns: maxExchangeTurns)
        }
        invalidateDirectoryRead()
        cloudGroups.insert(group, at: 0)
        await saveCloudDirectory()
        guard cloudSession == session, !Task.isCancelled else { throw CancellationError() }
        return group
    }

    func renameCloudGroup(_ conversationID: String, title: String) async throws {
        let updated = try await manageCloudAgent {
            try await $0.renameGroup(conversationId: conversationID, title: title)
        }
        invalidateDirectoryRead()
        if let index = cloudGroups.firstIndex(where: { $0.id == updated.id }) {
            cloudGroups[index] = updated
        } else {
            cloudGroups.insert(updated, at: 0)
        }
        await saveCloudDirectory()
    }

    func deleteCloudGroup(_ id: String) async throws {
        try await manageCloudAgent { try await $0.deleteGroup(conversationId: id) }
        invalidateDirectoryRead()
        cloudGroups.removeAll { $0.id == id }
        unsubscribeCloudConversation(id)
        cloudSendTasks.removeValue(forKey: id)?.task.cancel()
        pendingCloudSends.removeValue(forKey: id)
        cloudMessages.removeValue(forKey: id)
        lastReceivedSeq.removeValue(forKey: id)
        cloudTypingConversations.remove(id)
        cloudStoppedConversations.remove(id)
        let account = activeAccountID
        await saveCloudDirectory()
        if let account { await cloudCache.removeConversation(accountID: account, conversationId: id) }
    }

    private func saveCloudDirectory() async {
        guard let account = activeAccountID else { return }
        let directory = CloudContactsPayload(contacts: cloudContacts, groups: cloudGroups,
                                             directConversations: cloudDirectConversations)
        await cloudCache.saveDirectory(directory, accountID: account)
    }

    func directConversation(for contact: CloudAgentContact) -> CloudConversation? {
        cloudDirectConversations.first {
            $0.id == contact.directConversationId || $0.members.contains {
                $0.memberType == "agent" && $0.memberId == contact.id
            }
        }
    }

    func openCloudContact(_ contact: CloudAgentContact) async throws -> CloudConversation {
        if let conversation = directConversation(for: contact) {
            return conversation
        }
        let session = cloudSession
        let conversation = try await performCloudAction { try await $0.direct(agentId: contact.id) }
        invalidateDirectoryRead()
        cloudDirectConversations.removeAll { $0.id == conversation.id }
        cloudDirectConversations.append(conversation)
        await saveCloudDirectory()
        guard cloudSession == session, !Task.isCancelled else { throw CancellationError() }
        return conversation
    }

    func cloudAvatarStatus(for id: String) async throws -> CloudAvatarStatus {
        let status = try await manageCloudAgent { try await $0.avatarStatus(agentId: id) }
        guard status.agent.id == id else { throw CloudAgentClientError.invalidResponse }
        if cloudContacts.first(where: { $0.id == id }) != status.agent {
            updateCloudContact(status.agent)
        }
        return status
    }

    func changeCloudAvatar(for id: String, action: (CloudAgentClient) async throws -> CloudAgentContact) async throws {
        guard cloudContacts.first(where: { $0.id == id })?.capacities?.contains("editAgent") != false else {
            throw CloudAgentClientError.invalidResponse
        }
        let updated = try await manageCloudAgent(action)
        guard updated.id == id else { throw CloudAgentClientError.invalidResponse }
        updateCloudContact(updated)
    }

    func retryCloudAvatar(for contact: CloudAgentContact) async throws {
        let updated = try await performCloudAction {
            try await $0.generateAvatar(agentId: contact.id, prompt: contact.avatarPrompt)
        }
        updateCloudContact(updated)
    }

    func cloudAvatar(for contact: CloudAgentContact) async throws -> Data {
        let revision = "\(contact.avatarStatus)-\(contact.avatarUpdatedAt ?? "")"
        if let account = activeAccountID,
           let cached = await cloudCache.avatarData(accountID: account, agentId: contact.id, revision: revision) {
            return cached
        }
        let data = try await performCloudAction { try await $0.avatar(for: contact) }
        if let account = activeAccountID {
            await cloudCache.saveAvatarData(data, accountID: account, agentId: contact.id, revision: revision)
        }
        return data
    }

    func existingCloudAttachmentPath(for attachment: CloudMessageAttachment) -> String? {
        guard let account = activeAccountID else { return nil }
        return cloudCache.existingAttachmentFileURL(
            accountID: account,
            attachmentId: attachment.id,
            filename: attachment.filename
        )?.path
    }

    func downloadCloudAttachment(_ attachment: CloudMessageAttachment) async throws -> URL {
        if let account = activeAccountID,
           let cached = await cloudCache.cachedAttachmentURL(
               accountID: account, attachmentId: attachment.id, filename: attachment.filename
           ) {
            return cached
        }
        let data = try await performCloudAction { try await $0.downloadAttachment(id: attachment.id) }
        if let account = activeAccountID,
           let saved = await cloudCache.saveAttachmentData(
               data, accountID: account, attachmentId: attachment.id, filename: attachment.filename
           ) {
            return saved
        }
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
        let account = activeAccountID
        cloudSubscription = Task { [weak self] in
            guard let self else { return }
            if let account, cloudMessages[id]?.isEmpty ?? true,
               let cached = await cloudCache.loadConversation(accountID: account, conversationId: id),
               !Task.isCancelled, cloudSession == session, cloudSubscriptionID == subscriptionID {
                cloudMessages[id] = cached.messages
                lastReceivedSeq[id] = max(lastReceivedSeq[id, default: 0], cached.lastReceivedSeq)
            }
            let cursor = lastReceivedSeq[id, default: 0]
            for await event in cloudTransport.events(conversationId: id, afterSeq: cursor) {
                guard !Task.isCancelled, self.cloudSession == session,
                      self.cloudSubscriptionID == subscriptionID else { return }
                switch event {
                case .messages(let messages, let lastSeq):
                    mergeCloudMessages(messages, in: id, lastSeq: lastSeq)
                    if messages.contains(where: { $0.senderType == "agent" && !$0.isDeleted }) {
                        cloudTypingConversations.remove(id)
                    }
                    if let pending = pendingCloudSends[id],
                       messages.contains(where: { $0.conversationId == id && $0.clientMessageId == pending.clientMessageID }) {
                        pendingCloudSends.removeValue(forKey: id)
                        cloudSendTasks.removeValue(forKey: id)?.task.cancel()
                        MobileHaptics.connected()
                    }
                    scheduleCloudRead(in: id)
                case .agentRead(let receipt):
                    if let updated = cloudMessages[id]?.last(where: { $0.id == receipt.messageId })?.applying(receipt) {
                        mergeCloudMessages([updated], in: id)
                    }
                case .messagesDeleted(let deletedIDs):
                    removeCloudMessages(deletedIDs, in: id)
                case .cleared(let upToSeq):
                    clearCachedCloudMessages(upToSeq: upToSeq, in: id)
                case .agentPoses(let poses):
                    cloudAgentPoses = poses
                case .typing(let active):
                    if active {
                        cloudTypingConversations.insert(id)
                        cloudStoppedConversations.remove(id)
                    } else {
                        cloudTypingConversations.remove(id)
                    }
                case .connected:
                    cloudConnection = .connected
                    scheduleCloudRead(in: id)
                case .reconnecting:
                    cloudAgentPoses.removeAll()
                    cloudConnection = .reconnecting
                case .stopped:
                    cloudAgentPoses.removeAll()
                    cloudStoppedConversations.insert(id)
                    cloudTypingConversations.remove(id)
                case .revoked:
                    cloudAgentPoses.removeAll()
                    cloudConnection = .revoked
                    cloudReadTask?.cancel()
                    cloudSendTasks.removeValue(forKey: id)?.task.cancel()
                    pendingCloudSends.removeValue(forKey: id)
                    cloudMessages.removeValue(forKey: id)
                    lastReceivedSeq.removeValue(forKey: id)
                    cloudTypingConversations.remove(id)
                    if let account {
                        let cache = cloudCache
                        Task { await cache.removeConversation(accountID: account, conversationId: id) }
                    }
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
        cloudAgentPoses.removeAll()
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
        if activeCloudConversationID == conversationID { cloudAgentPoses.removeAll() }
        cloudStoppedConversations.insert(conversationID)
    }

    func sendCloudMessage(_ text: String, files: [MobileAgentAttachmentDraft.File] = [],
                          mentionedAgentIDs: [String] = [], projects: [ProjectMentionSelection] = [],
                          replyToMessageID: String? = nil,
                          replyQuote: String? = nil, in conversationID: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cloudTransport != nil, !text.isEmpty || !files.isEmpty,
              files.count <= 10, text.utf16.count <= 32_000,
              pendingCloudSends[conversationID] == nil,
              activeCloudConversationID != conversationID || cloudConnection != .revoked else { return false }
        cloudStoppedConversations.remove(conversationID)
        pendingCloudSends[conversationID] = FlowcyCloudPendingSend(
            text: text, files: files, mentionedAgentIDs: mentionedAgentIDs, projects: projects,
            replyToMessageID: replyToMessageID, replyQuote: replyQuote,
            phase: files.isEmpty ? .sending : .uploading
        )
        deliverCloudMessage(in: conversationID)
        return true
    }

    func sendCloudTapback(
        reaction: String,
        message: String,
        targetMessageID: String?,
        ownMessageID: String?,
        formattedText: String,
        in conversationID: String
    ) async throws {
        let receipt = try await performCloudAction {
            try await $0.sendTapback(
                conversationId: conversationID,
                reaction: reaction,
                message: message,
                targetMessageId: targetMessageID,
                ownMessageId: ownMessageID,
                formattedText: formattedText,
                clientMessageId: UUID().uuidString
            )
        }
        mergeCloudMessages([receipt], in: conversationID)
    }

    func deleteCloudMessage(_ messageID: String, in conversationID: String) async throws {
        try await performCloudAction { try await $0.deleteMessage(conversationId: conversationID, messageId: messageID) }
        removeCloudMessages([messageID], in: conversationID)
    }

    func clearCloudMessages(in conversationID: String) async throws {
        let clearedSeq = try await performCloudAction { try await $0.clearMessages(conversationId: conversationID) }
        clearCachedCloudMessages(upToSeq: clearedSeq, in: conversationID)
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
                let metadata = CloudChatMentions.metadata(projects: pending.projects, replyQuote: pending.replyQuote)
                let message = try await cloudTransport.postMessage(
                    conversationId: id, text: pending.text, attachmentIds: uploaded,
                    mentionedAgentIds: pending.mentionedAgentIDs, clientMessageId: pending.clientMessageID,
                    replyToMessageId: pending.replyToMessageID, metadata: metadata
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

    private func mergeCloudMessages(_ messages: [CloudMessage], in id: String, lastSeq: Int? = nil) {
        let incoming = messages.filter { $0.conversationId == id }
        var bySeq = Dictionary(uniqueKeysWithValues: cloudMessages[id, default: []].map { ($0.seq, $0) })
        for message in incoming {
            if message.isDeleted {
                bySeq.removeValue(forKey: message.seq)
            } else {
                bySeq[message.seq] = message.preservingRead(from: bySeq[message.seq])
            }
        }
        let sorted = bySeq.values.sorted { $0.seq < $1.seq }
        cloudMessages[id] = sorted
        // A send receipt can arrive before earlier messages in the stream.
        if let lastSeq {
            lastReceivedSeq[id] = max(lastReceivedSeq[id, default: 0], lastSeq)
        }
        persistCloudConversation(id: id, messages: sorted, lastSeq: lastReceivedSeq[id, default: 0])
    }

    private func removeCloudMessages(_ messageIDs: [String], in id: String) {
        let deleted = Set(messageIDs)
        guard !deleted.isEmpty else { return }
        var current = cloudMessages[id, default: []]
        current.removeAll { deleted.contains($0.id) }
        cloudMessages[id] = current
        persistCloudConversation(id: id, messages: current, lastSeq: lastReceivedSeq[id, default: 0])
    }

    private func clearCachedCloudMessages(upToSeq: Int, in id: String) {
        var current = cloudMessages[id, default: []]
        current.removeAll { $0.seq <= upToSeq }
        cloudMessages[id] = current
        let resolvedSeq = max(lastReceivedSeq[id, default: 0], upToSeq)
        lastReceivedSeq[id] = resolvedSeq
        cloudTypingConversations.remove(id)
        if activeCloudConversationID == id { cloudAgentPoses.removeAll() }
        persistCloudConversation(id: id, messages: current, lastSeq: resolvedSeq)
    }

    private func persistCloudConversation(id: String, messages: [CloudMessage], lastSeq: Int) {
        guard let account = activeAccountID else { return }
        let cached = CloudCachedConversation(messages: messages, lastReceivedSeq: lastSeq, lastReadSeq: lastSeq)
        let cache = cloudCache
        Task { await cache.saveConversation(cached, accountID: account, conversationId: id) }
    }
}

extension FlowcyChatMessage {
    var isTranscriptVisible: Bool {
        role != "tool" && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(toolCalls ?? []).isEmpty)
    }
}
