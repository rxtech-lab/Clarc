import CryptoKit
import Foundation
import Observation
import RxCodeCore

/// Chat lifetime is independent of tabs and the paired remote workspace.
@MainActor @Observable
final class FlowcyAgentState {
    struct CloudModel: Identifiable { let id: String; let alias: String }
    private(set) var models: [CloudModel] = []
    private(set) var loadingModels = false
    var selectedModelID: String? { didSet { persist() } }
    var modelError: String?
    @ObservationIgnored private var catalogRequest = UUID()

    func loadModels() async {
        guard let account = accountID else { return }
        let request = UUID()
        catalogRequest = request
        loadingModels = true
        modelError = nil
        defer { if catalogRequest == request { loadingModels = false } }
        do {
            let response = try await api.read("agent/models")
            guard account == accountID, catalogRequest == request else { return }
            try Task.checkCancellation()
            guard let entries = response["models"]?.arrayValue else { throw FlowcyError.protocolError }
            models = try entries.map { entry in
                guard let id = entry["modelId"]?.stringValue, let alias = entry["alias"]?.stringValue else { throw FlowcyError.protocolError }
                return CloudModel(id: id, alias: alias)
            }
            if !models.contains(where: { $0.id == selectedModelID }) { selectedModelID = nil }
        } catch is CancellationError {
        } catch {
            guard account == accountID, catalogRequest == request else { return }
            modelError = error.localizedDescription
        }
    }

    var conversations: [FlowcyConversation] = []
    private(set) var activeConversationID: UUID = UUID()
    private(set) var messages: [FlowcyChatMessage] = []
    private(set) var isStreaming = false
    private(set) var progress: String?
    var error: String?
    private(set) var canRetry = false
    private(set) var retryAt: Date?
    var pendingTool: FlowcyPendingTool?

    @ObservationIgnored let api: FlowcyAPI
    @ObservationIgnored let outcomeTransport: any FlowcyOutcomeTransport
    @ObservationIgnored private let storageDirectory: URL?

    @ObservationIgnored let makeCloudTransport: (String) -> any FlowcyCloudTransport
    @ObservationIgnored var cloudTransport: (any FlowcyCloudTransport)?
    @ObservationIgnored var cloudSession = UUID()
    @ObservationIgnored var cloudDirectoryRequest = UUID()
    @ObservationIgnored var cloudSubscription: Task<Void, Never>?
    @ObservationIgnored var cloudSubscriptionID = UUID()
    @ObservationIgnored var cloudReadTask: Task<Void, Never>?
    @ObservationIgnored var cloudSendTasks: [String: FlowcyCloudSendTask] = [:]
    var cloudContacts: [CloudAgentContact] = []
    var cloudGroups: [CloudConversation] = []
    var cloudDirectConversations: [CloudConversation] = []
    var cloudDirectoryLoading = false
    var cloudDirectoryError: String?
    var cloudMessages: [String: [CloudMessage]] = [:]
    var lastReceivedSeq: [String: Int] = [:]
    var pendingCloudSends: [String: FlowcyCloudPendingSend] = [:]
    var activeCloudConversationID: String?
    var cloudConnection: FlowcyCloudConnection = .idle
    var cloudStoppedConversations: Set<String> = []
    var cloudTypingConversations: Set<String> = []
    var cloudAgentPoses: [String: String] = [:]
    @ObservationIgnored var cloudCache: CloudAgentCache = .shared
    private var restoredConversationIDs: Set<UUID> = []

    init(
        api: FlowcyAPI? = nil,
        outcomeTransport: (any FlowcyOutcomeTransport)? = nil,
        storageDirectory: URL? = nil,
        cloudTransport: @escaping (String) -> any FlowcyCloudTransport = FlowcyAgentState.accountCloudTransport
    ) {
        let resolvedAPI = api ?? FlowcyAPI()
        self.api = resolvedAPI
        self.outcomeTransport = outcomeTransport ?? FlowcyAPIOutcomeTransport(api: resolvedAPI)
        self.storageDirectory = storageDirectory
        self.makeCloudTransport = cloudTransport
    }

    @ObservationIgnored private var runsByConversation: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeRequestByConversation: [UUID: UUID] = [:]
    @ObservationIgnored var generationByConversation: [UUID: UUID] = [:]
    @ObservationIgnored private var progressByConversation: [UUID: String] = [:]
    @ObservationIgnored var pendingToolByConversation: [UUID: FlowcyPendingTool] = [:]
    @ObservationIgnored var approvalByConversation: [UUID: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored var performedWriteByConversation: [UUID: Bool] = [:]
    @ObservationIgnored private var retryableConversations: Set<UUID> = []
    private(set) var activeAccountID: String?
    private var accountID: String? { get { activeAccountID } set { activeAccountID = newValue } }
    /// Cleared when the chat endpoint predates `show_ui` and rejects the declaration.
    @ObservationIgnored var declaresLocalTools = true
    /// Cleared when the chat endpoint rejects conversation/request metadata fields.
    @ObservationIgnored var sendsConversationMetadata = true

    /// Tools the phone answers itself instead of calling the Flowcy MCP service.
    nonisolated static let localTools = [
        FlowcyTool(name: JSONUITool.flowcyName, description: JSONUITool.description, inputSchema: JSONUITool.inputSchema, annotations: .object(["readOnlyHint": .bool(true)])),
    ]

    /// Legacy v1 single-conversation persistence format.
    private struct LegacySaved: Codable {
        let messages: [FlowcyChatMessage]
        let history: [JSONValue]
        var selectedModelID: String? = nil
    }

    /// Multi-conversation persistence format with stable conversation IDs and outcome dedup state.
    private struct AccountStore: Codable {
        var version: Int = 2
        var activeConversationID: UUID
        var conversations: [FlowcyConversation]
        var selectedModelID: String? = nil
    }

    private var file: URL? {
        guard let accountID else { return nil }
        let name = Data(accountID.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        let dir = storageDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("FlowcyChat", isDirectory: true)
        return dir?.appendingPathComponent(name + ".json")
    }

    func conversationIndex(for id: UUID) -> Int? {
        conversations.firstIndex { $0.id == id }
    }

    private func ensureActiveConversationExists() -> Int {
        if let idx = conversationIndex(for: activeConversationID) { return idx }
        let fresh = FlowcyConversation(id: activeConversationID)
        conversations.insert(fresh, at: 0)
        return 0
    }

    func syncActiveConversationSnapshot() {
        if let idx = conversationIndex(for: activeConversationID) {
            messages = conversations[idx].messages
        } else {
            messages = []
        }
        isStreaming = runsByConversation[activeConversationID] != nil
        progress = progressByConversation[activeConversationID]
        pendingTool = pendingToolByConversation[activeConversationID]
        canRetry = retryableConversations.contains(activeConversationID)
    }

    func conversation(id: UUID) -> FlowcyConversation? {
        conversations.first { $0.id == id }
    }

    func restore(accountID: String?) {
        guard accountID != self.accountID else { return }
        resetCloudState(for: accountID)
        cancelAllConversations()
        retryAt = nil
        error = nil
        self.accountID = nil
        catalogRequest = UUID()
        loadingModels = false
        models = []
        selectedModelID = nil
        self.accountID = accountID
        modelError = nil
        conversations = []
        restoredConversationIDs = []
        activeConversationID = UUID()
        messages = []
        isStreaming = false
        progress = nil
        canRetry = false
        pendingTool = nil

        guard let accountID else { return }

        if let file, let data = try? Data(contentsOf: file), data.count <= 4_000_000 {
            if let store = try? JSONDecoder().decode(AccountStore.self, from: data),
               !store.conversations.isEmpty {
                conversations = store.conversations
                restoredConversationIDs = Set(conversations.map(\.id))
                if conversations.contains(where: { $0.id == store.activeConversationID }) {
                    activeConversationID = store.activeConversationID
                } else {
                    activeConversationID = conversations[0].id
                }
                selectedModelID = store.selectedModelID
                syncActiveConversationSnapshot()
                return
            }
            if let legacy = try? JSONDecoder().decode(LegacySaved.self, from: data) {
                let migratedID = FlowcyConversation.migratedID(forAccount: accountID)
                let migrated = FlowcyConversation(
                    id: migratedID,
                    messages: legacy.messages,
                    history: legacy.history
                )
                conversations = [migrated]
                restoredConversationIDs = [migrated.id]
                activeConversationID = migratedID
                selectedModelID = legacy.selectedModelID
                syncActiveConversationSnapshot()
                // Persist v2 migration immediately so the stable ID survives restarts.
                persist()
                return
            }
        }

        let initial = FlowcyConversation()
        conversations = [initial]
        activeConversationID = initial.id
        syncActiveConversationSnapshot()
    }

    /// An account can have empty placeholder conversations in either cache format.
    var earlierChats: [FlowcyConversation] {
        conversations.filter { conversation in
            restoredConversationIDs.contains(conversation.id)
                && conversation.messages.contains(where: \.isTranscriptVisible)
        }
    }

    func earlierChat(id: UUID) -> FlowcyConversation? {
        earlierChats.first { $0.id == id }
    }

    /// Starts a fresh conversation with a new stable ID while leaving earlier
    /// conversations (and any background work attached to them) intact and accessible.
    @discardableResult
    func newChat() -> UUID {
        let fresh = FlowcyConversation()
        conversations.insert(fresh, at: 0)
        activeConversationID = fresh.id
        error = nil
        syncActiveConversationSnapshot()
        persist()
        MobileHaptics.buttonTap()
        return fresh.id
    }

    /// Switches to an existing conversation in the current account without cancelling
    /// unrelated in-flight requests in other conversations.
    func selectConversation(_ id: UUID) {
        guard conversationIndex(for: id) != nil else { return }
        activeConversationID = id
        error = nil
        syncActiveConversationSnapshot()
        persist()
    }

    func deleteMessage(_ id: UUID, in conversationID: UUID) throws {
        guard !restoredConversationIDs.contains(conversationID) else {
            throw FlowcyError.message("Earlier chats are read-only.")
        }
        guard let index = conversationIndex(for: conversationID),
              let position = conversations[index].messages.firstIndex(where: { $0.id == id }) else { return }
        if runsByConversation[conversationID] != nil,
           conversations[index].messages[position].role == "assistant",
           position == conversations[index].messages.indices.last {
            throw FlowcyError.message(String(localized: "Wait for the agent to finish this message."))
        }
        let previous = conversations[index]
        conversations[index].messages.remove(at: position)
        guard persistThrowing() else {
            conversations[index] = previous
            throw FlowcyError.message(String(localized: "Could not save this conversation on the device."))
        }
        syncActiveConversationSnapshot()
    }

    /// Deletes a conversation and cancels any work belonging specifically to it.
    func deleteConversation(_ id: UUID) {
        guard !restoredConversationIDs.contains(id) else { return }
        cancelConversation(id)
        conversations.removeAll { $0.id == id }
        if conversations.isEmpty {
            let fresh = FlowcyConversation()
            conversations = [fresh]
            activeConversationID = fresh.id
        } else if activeConversationID == id {
            activeConversationID = conversations[0].id
        }
        syncActiveConversationSnapshot()
        persist()
    }

    /// Cancels the active conversation's current request and records cancellation
    /// so late results cannot reopen it.
    func cancel() {
        cancelConversation(activeConversationID)
        syncActiveConversationSnapshot()
    }

    /// Cancels a specific request in a conversation and notifies the transport.
    func cancelRequest(_ requestID: UUID, in conversationID: UUID? = nil) {
        let targetID = conversationID ?? activeConversationID
        guard let idx = conversationIndex(for: targetID) else { return }
        conversations[idx].cancelledRequestIDs.insert(requestID)
        if let reqIdx = conversations[idx].pendingRequests.firstIndex(where: { $0.id == requestID }) {
            conversations[idx].pendingRequests[reqIdx].state = .cancelled
            conversations[idx].pendingRequests[reqIdx].updatedAt = .now
        }
        if activeRequestByConversation[targetID] == requestID {
            generationByConversation[targetID] = UUID()
            runsByConversation.removeValue(forKey: targetID)?.cancel()
            activeRequestByConversation.removeValue(forKey: targetID)
            progressByConversation.removeValue(forKey: targetID)
            retryableConversations.remove(targetID)
            approve(false, in: targetID)
        }
        persist()
        syncActiveConversationSnapshot()
        if let accountID {
            let transport = outcomeTransport
            Task {
                try? await transport.cancelRequest(requestID: requestID, accountID: accountID, conversationID: targetID)
            }
        }
    }

    private func cancelConversation(_ conversationID: UUID) {
        let wasStreaming = runsByConversation[conversationID] != nil
        if let requestID = activeRequestByConversation[conversationID] {
            if let idx = conversationIndex(for: conversationID) {
                conversations[idx].cancelledRequestIDs.insert(requestID)
                if let reqIdx = conversations[idx].pendingRequests.firstIndex(where: { $0.id == requestID }) {
                    conversations[idx].pendingRequests[reqIdx].state = .cancelled
                    conversations[idx].pendingRequests[reqIdx].updatedAt = .now
                }
            }
            if let accountID {
                let transport = outcomeTransport
                Task {
                    try? await transport.cancelRequest(requestID: requestID, accountID: accountID, conversationID: conversationID)
                }
            }
        }
        generationByConversation[conversationID] = UUID()
        runsByConversation.removeValue(forKey: conversationID)?.cancel()
        activeRequestByConversation.removeValue(forKey: conversationID)
        progressByConversation.removeValue(forKey: conversationID)
        retryableConversations.remove(conversationID)
        approve(false, in: conversationID)
        if wasStreaming { persist() }
    }

    private func cancelAllConversations() {
        for conversationID in Array(runsByConversation.keys) {
            generationByConversation[conversationID] = UUID()
            runsByConversation.removeValue(forKey: conversationID)?.cancel()
            approve(false, in: conversationID)
        }
        runsByConversation.removeAll()
        activeRequestByConversation.removeAll()
        generationByConversation.removeAll()
        progressByConversation.removeAll()
        pendingToolByConversation.removeAll()
        approvalByConversation.removeAll()
        performedWriteByConversation.removeAll()
        retryableConversations.removeAll()
    }

    func approve(_ allowed: Bool) {
        let conversationID = pendingTool?.conversationID ?? activeConversationID
        approve(allowed, in: conversationID)
    }

    private func approve(_ allowed: Bool, in conversationID: UUID) {
        let tool = pendingToolByConversation.removeValue(forKey: conversationID)
        if pendingTool?.conversationID == conversationID { pendingTool = nil }
        if let tool, let idx = conversationIndex(for: conversationID),
           let reqIdx = conversations[idx].pendingRequests.firstIndex(where: { $0.id == tool.requestID }) {
            conversations[idx].pendingRequests[reqIdx].state = allowed ? .running : .running
            conversations[idx].pendingRequests[reqIdx].updatedAt = .now
            persist()
        }
        approvalByConversation.removeValue(forKey: conversationID)?.resume(returning: allowed)
    }

    func retry(tools: FlowcyToolsState, cloud: MobileCloudState) {
        guard canRetry, !isStreaming, accountID != nil, canSubmit(),
              !restoredConversationIDs.contains(activeConversationID) else { return }
        let conversationID = activeConversationID
        let requestID = activeRequestByConversation[conversationID] ?? UUID()
        // Resume the rejected model step with its existing tool results and user message.
        // Completed mutations must never be replayed by resubmitting the original prompt.
        start(conversationID: conversationID, requestID: requestID, tools: tools, cloud: cloud)
    }

    func canSubmit(at date: Date = Date()) -> Bool {
        retryAt.map { date >= $0 } ?? true
    }

    /// Registers a pending request tied to its originating account, conversation, and optional job.
    @discardableResult
    func registerPendingRequest(
        id: UUID = UUID(),
        conversationID: UUID? = nil,
        jobID: String? = nil,
        prompt: String
    ) -> FlowcyPendingRequest? {
        guard let accountID else { return nil }
        let targetID = conversationID ?? activeConversationID
        guard let idx = conversationIndex(for: targetID) else { return nil }
        let request = FlowcyPendingRequest(
            id: id,
            accountID: accountID,
            conversationID: targetID,
            jobID: jobID,
            prompt: prompt
        )
        conversations[idx].pendingRequests.append(request)
        conversations[idx].updatedAt = .now
        persist()
        return request
    }

    func send(
        _ prompt: String,
        referencedProjects: [ProjectMentionSelection] = [],
        tools: FlowcyToolsState,
        cloud: MobileCloudState
    ) {
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isStreaming, let accountID, canSubmit(),
              !restoredConversationIDs.contains(activeConversationID) else { return }
        let idx = ensureActiveConversationExists()
        let conversationID = conversations[idx].id
        let reconciled = ProjectMentionMatcher.reconcileSelections(referencedProjects, in: prompt)
            .filter { $0.scope == .flowcyAccount && $0.scopeID == accountID }
        let requestID = UUID()

        performedWriteByConversation[conversationID] = false
        conversations[idx].messages.append(.init(role: "user", text: prompt, referencedProjects: reconciled))
        if conversations[idx].title == "New Chat" {
            let line = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
            conversations[idx].title = line.count > 48 ? String(line.prefix(47)) + "…" : line
        }
        conversations[idx].updatedAt = .now

        let pending = FlowcyPendingRequest(
            id: requestID,
            accountID: accountID,
            conversationID: conversationID,
            prompt: prompt
        )
        conversations[idx].pendingRequests.append(pending)

        let lookup = ScopedProjectLookup(
            scope: .flowcyAccount,
            scopeID: accountID,
            candidates: reconciled.map {
                ProjectMentionCandidate(id: $0.id, name: $0.name, detail: $0.detail, scope: $0.scope, scopeID: $0.scopeID)
            }
        )
        var userContent = prompt
        if let mentionContext = ProjectMentionMatcher.promptContext(for: reconciled.map(\.id), lookup: lookup) {
            userContent += "\n\n" + mentionContext
        }
        userContent += "\n\nAvailable account projects: " + cloud.projects.map { "\($0.title) (project: \($0.id))" }.joined(separator: ", ")
        conversations[idx].history.append(.object(["role": .string("user"), "content": .string(userContent)]))
        syncActiveConversationSnapshot()
        persist()

        start(conversationID: conversationID, requestID: requestID, tools: tools, cloud: cloud)
    }

    // MARK: - Live Streaming Turn

    private func start(conversationID: UUID, requestID: UUID, tools: FlowcyToolsState, cloud: MobileCloudState) {
        if conversationID == activeConversationID {
            error = nil
            retryAt = nil
        }
        retryableConversations.remove(conversationID)
        let current = UUID()
        generationByConversation[conversationID] = current
        activeRequestByConversation[conversationID] = requestID
        let modelID = selectedModelID

        runsByConversation[conversationID] = Task {
            defer {
                if generationByConversation[conversationID] == current {
                    runsByConversation.removeValue(forKey: conversationID)
                    progressByConversation.removeValue(forKey: conversationID)
                    if !retryableConversations.contains(conversationID) {
                        activeRequestByConversation.removeValue(forKey: conversationID)
                    }
                    persist()
                    if conversationID == activeConversationID {
                        syncActiveConversationSnapshot()
                    }
                }
            }
            do {
                if !tools.isConnected {
                    setProgress("Loading tools…", for: conversationID)
                    await tools.connect()
                }
                try Task.checkCancellation()
                guard generationByConversation[conversationID] == current else { throw CancellationError() }
                guard tools.isConnected else {
                    throw tools.failure ?? FlowcyError.message(tools.error ?? "Could not load Flowcy tools. Try again.")
                }
                try await turn(
                    conversationID: conversationID,
                    requestID: requestID,
                    tools: tools,
                    cloud: cloud,
                    current: current,
                    modelID: modelID
                )
                try Task.checkCancellation()
                if generationByConversation[conversationID] == current {
                    markRequestState(.completed, requestID: requestID, in: conversationID)
                    if conversationID == activeConversationID {
                        MobileHaptics.streamFinished()
                    }
                }
            } catch is CancellationError {
            } catch {
                guard generationByConversation[conversationID] == current else { return }
                var canRetryThis = false
                switch error {
                case let FlowcyError.rateLimited(_, date), let FlowcyError.spendingLimited(date):
                    canRetryThis = true
                    retryableConversations.insert(conversationID)
                    retryAt = date
                default:
                    markRequestState(.failed, requestID: requestID, in: conversationID)
                }
                if conversationID == activeConversationID {
                    self.canRetry = canRetryThis
                    self.error = error.localizedDescription
                    if canRetryThis { self.error? += " Your prompt is saved; it will not be sent automatically." }
                    if performedWriteByConversation[conversationID] == true && !canRetryThis {
                        self.error? += " A tool action was already submitted. Check its result before sending another prompt."
                    }
                    MobileHaptics.connectionError()
                }
            }
        }
        if conversationID == activeConversationID {
            syncActiveConversationSnapshot()
        }
    }

    func setProgress(_ value: String?, for conversationID: UUID) {
        progressByConversation[conversationID] = value
        if conversationID == activeConversationID { progress = value }
    }

    func markRequestState(_ state: FlowcyPendingRequest.State, requestID: UUID, in conversationID: UUID) {
        guard let idx = conversationIndex(for: conversationID),
              let reqIdx = conversations[idx].pendingRequests.firstIndex(where: { $0.id == requestID }) else { return }
        if conversations[idx].cancelledRequestIDs.contains(requestID) { return }
        conversations[idx].pendingRequests[reqIdx].state = state
        conversations[idx].pendingRequests[reqIdx].updatedAt = .now
    }

    func mutateMessage(id: UUID, in conversationID: UUID, _ mutate: (inout FlowcyChatMessage) -> Void) {
        guard let convIdx = conversationIndex(for: conversationID),
              let msgIdx = conversations[convIdx].messages.firstIndex(where: { $0.id == id }) else { return }
        mutate(&conversations[convIdx].messages[msgIdx])
        conversations[convIdx].updatedAt = .now
        if conversationID == activeConversationID {
            messages = conversations[convIdx].messages
        }
    }

    @discardableResult
    func persistThrowing() -> Bool {
        guard let file else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let store = AccountStore(
                activeConversationID: activeConversationID,
                conversations: conversations,
                selectedModelID: selectedModelID
            )
            let data = try JSONEncoder().encode(store)
            guard data.count <= 4_000_000 else {
                error = "This chat is too large to save. Start a new chat."
                return false
            }
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            return true
        } catch {
            self.error = "Could not save this conversation on the device."
            return false
        }
    }

    func persist() {
        _ = persistThrowing()
    }
}
