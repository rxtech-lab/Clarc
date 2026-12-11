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

    private(set) var conversations: [FlowcyConversation] = []
    private(set) var activeConversationID: UUID = UUID()
    private(set) var messages: [FlowcyChatMessage] = []
    private(set) var isStreaming = false
    private(set) var progress: String?
    var error: String?
    private(set) var canRetry = false
    private(set) var retryAt: Date?
    var pendingTool: FlowcyPendingTool?

    @ObservationIgnored private let api: FlowcyAPI
    @ObservationIgnored private let outcomeTransport: any FlowcyOutcomeTransport
    @ObservationIgnored private let storageDirectory: URL?

    init(
        api: FlowcyAPI? = nil,
        outcomeTransport: (any FlowcyOutcomeTransport)? = nil,
        storageDirectory: URL? = nil
    ) {
        let resolvedAPI = api ?? FlowcyAPI()
        self.api = resolvedAPI
        self.outcomeTransport = outcomeTransport ?? FlowcyAPIOutcomeTransport(api: resolvedAPI)
        self.storageDirectory = storageDirectory
    }

    @ObservationIgnored private var runsByConversation: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeRequestByConversation: [UUID: UUID] = [:]
    @ObservationIgnored private var generationByConversation: [UUID: UUID] = [:]
    @ObservationIgnored private var progressByConversation: [UUID: String] = [:]
    @ObservationIgnored private var pendingToolByConversation: [UUID: FlowcyPendingTool] = [:]
    @ObservationIgnored private var approvalByConversation: [UUID: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private var performedWriteByConversation: [UUID: Bool] = [:]
    @ObservationIgnored private var retryableConversations: Set<UUID> = []
    private(set) var activeAccountID: String?
    private var accountID: String? { get { activeAccountID } set { activeAccountID = newValue } }
    /// Cleared when the chat endpoint predates `show_ui` and rejects the declaration.
    @ObservationIgnored private var declaresLocalTools = true
    /// Cleared when the chat endpoint rejects conversation/request metadata fields.
    @ObservationIgnored private var sendsConversationMetadata = true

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

    private func conversationIndex(for id: UUID) -> Int? {
        conversations.firstIndex { $0.id == id }
    }

    private func ensureActiveConversationExists() -> Int {
        if let idx = conversationIndex(for: activeConversationID) { return idx }
        let fresh = FlowcyConversation(id: activeConversationID)
        conversations.insert(fresh, at: 0)
        return 0
    }

    private func syncActiveConversationSnapshot() {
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
        guard canRetry, !isStreaming, accountID != nil, canSubmit() else { return }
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
        guard !prompt.isEmpty, !isStreaming, let accountID, canSubmit() else { return }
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

    // MARK: - Durable Outcome Delivery (Offline Retention & Save-Before-Ack)

    /// Fetches outcomes retained while the phone was offline and delivers each one
    /// into its originating conversation, saving to disk before acknowledging receipt.
    func syncPendingOutcomes() async {
        guard let accountID else { return }
        guard let outcomes = try? await outcomeTransport.fetchPendingOutcomes(accountID: accountID) else { return }
        for outcome in outcomes {
            _ = await deliverOutcome(outcome)
        }
    }

    /// Delivers a single outcome into its originating conversation.
    /// - Rejects outcomes belonging to a different account or missing conversation.
    /// - Discards outcomes for cancelled requests without reopening them.
    /// - Suppresses repeated unchanged `.statusUpdate` messages.
    /// - Deduplicates by `outcome.id` on replay after an interrupted acknowledgement.
    /// - Saves the conversation to disk BEFORE acknowledging receipt to the transport.
    @discardableResult
    func deliverOutcome(_ outcome: FlowcyJobOutcome) async -> Bool {
        guard let accountID, outcome.accountID == accountID else { return false }
        guard let idx = conversationIndex(for: outcome.conversationID) else {
            // Originating conversation was deleted; acknowledge to close delivery without leaking elsewhere.
            try? await outcomeTransport.acknowledgeOutcome(
                id: outcome.id,
                accountID: accountID,
                conversationID: outcome.conversationID
            )
            return false
        }

        // Cancelled request: late results must never reopen the request or post a reply.
        if conversations[idx].cancelledRequestIDs.contains(outcome.requestID) {
            try? await outcomeTransport.acknowledgeOutcome(
                id: outcome.id,
                accountID: accountID,
                conversationID: outcome.conversationID
            )
            return false
        }

        // Replay after an interrupted acknowledgement: recognize the saved ID and only re-ack.
        if conversations[idx].deliveredOutcomeIDs.contains(outcome.id)
            || conversations[idx].messages.contains(where: { $0.id == outcome.id }) {
            conversations[idx].deliveredOutcomeIDs.insert(outcome.id)
            _ = persistThrowing()
            try? await outcomeTransport.acknowledgeOutcome(
                id: outcome.id,
                accountID: accountID,
                conversationID: outcome.conversationID
            )
            return true
        }

        let trimmedText = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Suppress repeated unchanged status updates for the same request.
        if outcome.kind == .statusUpdate,
           let reqIdx = conversations[idx].pendingRequests.firstIndex(where: { $0.id == outcome.requestID }),
           let previous = conversations[idx].pendingRequests[reqIdx].lastStatusSummary,
           previous.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedText {
            conversations[idx].deliveredOutcomeIDs.insert(outcome.id)
            _ = persistThrowing()
            try? await outcomeTransport.acknowledgeOutcome(
                id: outcome.id,
                accountID: accountID,
                conversationID: outcome.conversationID
            )
            return false
        }

        let finalText = Self.resolvedOutcomeText(text: outcome.text, toolCalls: outcome.toolCalls)
        let message = FlowcyChatMessage(
            id: outcome.id,
            role: "assistant",
            text: finalText,
            toolCalls: outcome.toolCalls
        )
        conversations[idx].messages.append(message)
        if !finalText.isEmpty {
            conversations[idx].history.append(.object([
                "role": .string("assistant"),
                "content": .array([.object(["type": .string("text"), "text": .string(finalText)])]),
            ]))
        }
        conversations[idx].deliveredOutcomeIDs.insert(outcome.id)
        conversations[idx].updatedAt = .now

        if let reqIdx = conversations[idx].pendingRequests.firstIndex(where: { $0.id == outcome.requestID }) {
            if let jobID = outcome.jobID { conversations[idx].pendingRequests[reqIdx].jobID = jobID }
            conversations[idx].pendingRequests[reqIdx].updatedAt = .now
            switch outcome.kind {
            case .statusUpdate:
                conversations[idx].pendingRequests[reqIdx].lastStatusSummary = trimmedText
            case .needsApproval:
                conversations[idx].pendingRequests[reqIdx].state = .awaitingApproval
            case .result:
                conversations[idx].pendingRequests[reqIdx].state = .completed
            case .failure:
                conversations[idx].pendingRequests[reqIdx].state = .failed
            }
        }

        if outcome.conversationID == activeConversationID {
            syncActiveConversationSnapshot()
        }

        // Save to disk BEFORE acknowledging receipt so a crash before ack never loses the reply.
        guard persistThrowing() else { return false }

        do {
            try await outcomeTransport.acknowledgeOutcome(
                id: outcome.id,
                accountID: accountID,
                conversationID: outcome.conversationID
            )
        } catch {
            // Keep the saved message and deliveredOutcomeID; a future replay will recognize it and ack.
        }
        return true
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

    private func setProgress(_ value: String?, for conversationID: UUID) {
        progressByConversation[conversationID] = value
        if conversationID == activeConversationID { progress = value }
    }

    private func markRequestState(_ state: FlowcyPendingRequest.State, requestID: UUID, in conversationID: UUID) {
        guard let idx = conversationIndex(for: conversationID),
              let reqIdx = conversations[idx].pendingRequests.firstIndex(where: { $0.id == requestID }) else { return }
        if conversations[idx].cancelledRequestIDs.contains(requestID) { return }
        conversations[idx].pendingRequests[reqIdx].state = state
        conversations[idx].pendingRequests[reqIdx].updatedAt = .now
    }

    private func turn(
        conversationID: UUID,
        requestID: UUID,
        tools: FlowcyToolsState,
        cloud: MobileCloudState,
        current: UUID,
        modelID: String?
    ) async throws {
        // Each model step is separated from tool execution so writes can require native consent.
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard generationByConversation[conversationID] == current else { throw CancellationError() }
            setProgress(nil, for: conversationID)

            guard let currentHistory = conversationIndex(for: conversationID).map({ conversations[$0].history }) else {
                throw CancellationError()
            }

            func request(includingLocalTools: Bool, includeMetadata: Bool) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
                let available = tools.tools + (includingLocalTools ? Self.localTools : [])
                let declared = try available.map { tool -> JSONValue in
                    try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tool))
                }
                var fields: [String: JSONValue] = ["messages": .array(currentHistory), "tools": .array(declared)]
                if let modelID { fields["modelId"] = .string(modelID) }
                if includeMetadata {
                    fields["conversationId"] = .string(conversationID.uuidString)
                    fields["requestId"] = .string(requestID.uuidString)
                }
                let body: JSONValue = .object(fields)
                return try await api.request(path: "agent/chat", body: body)
            }

            let bytes: URLSession.AsyncBytes, response: HTTPURLResponse
            do {
                (bytes, response) = try await request(
                    includingLocalTools: declaresLocalTools,
                    includeMetadata: sendsConversationMetadata
                )
            } catch FlowcyError.transport(400) where sendsConversationMetadata {
                // Retry without metadata first in case an older endpoint validates strict keys.
                sendsConversationMetadata = false
                do {
                    (bytes, response) = try await request(
                        includingLocalTools: declaresLocalTools,
                        includeMetadata: false
                    )
                } catch FlowcyError.transport(400) where declaresLocalTools {
                    (bytes, response) = try await request(includingLocalTools: false, includeMetadata: false)
                    declaresLocalTools = false
                }
            } catch FlowcyError.transport(400) where declaresLocalTools {
                // The request is validated before metering, so retrying without the local tools is free.
                (bytes, response) = try await request(includingLocalTools: false, includeMetadata: false)
                declaresLocalTools = false
            }

            guard response.value(forHTTPHeaderField: "Content-Type")?.contains("application/x-ndjson") == true else {
                throw FlowcyError.protocolError
            }

            let messageID = UUID()
            guard let convIdx = conversationIndex(for: conversationID) else { throw CancellationError() }
            conversations[convIdx].messages.append(.init(id: messageID, role: "assistant", text: ""))
            conversations[convIdx].updatedAt = .now
            if conversationID == activeConversationID { syncActiveConversationSnapshot() }

            var calls: [(String, FlowcyTool, JSONValue)] = []
            var finished = false
            var text = ""
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard generationByConversation[conversationID] == current else { throw CancellationError() }
                if line.isEmpty { continue }
                guard line.utf8.count <= 1_000_000 else { throw FlowcyError.protocolError }
                let event = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
                switch event["type"]?.stringValue {
                case "text":
                    let delta = event["text"]?.stringValue ?? ""
                    text += delta
                    guard text.utf8.count <= 1_000_000 else { throw FlowcyError.protocolError }
                    mutateMessage(id: messageID, in: conversationID) { $0.text = text }
                case "tool-call":
                    guard let name = event["name"]?.stringValue, let id = event["id"]?.stringValue,
                          let tool = (tools.tools + Self.localTools).first(where: { $0.name == name }),
                          let arguments = event["arguments"] else { throw FlowcyError.protocolError }
                    calls.append((id, tool, arguments))
                    var input: [String: JSONValue] = ["arguments": arguments]
                    if case .object(let object) = arguments { input = object }
                    mutateMessage(id: messageID, in: conversationID) { message in
                        if message.toolCalls == nil { message.toolCalls = [] }
                        message.toolCalls?.append(ToolCall(id: id, name: name, input: input))
                    }
                case "finish": finished = true
                case "error": throw FlowcyError.message("The agent could not complete its response. Try again.")
                default: throw FlowcyError.protocolError
                }
            }
            guard finished else { throw FlowcyError.message("The reply was interrupted. Retry to continue.") }

            // Ensure replies that emit a `show_ui` card without prose also save an ordinary
            // plain-text summary so older clients and reopens always show a readable answer.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let convIdx = conversationIndex(for: conversationID),
               let msgIdx = conversations[convIdx].messages.firstIndex(where: { $0.id == messageID }),
               let toolCalls = conversations[convIdx].messages[msgIdx].toolCalls {
                let fallback = Self.resolvedOutcomeText(text: text, toolCalls: toolCalls)
                if !fallback.isEmpty {
                    text = fallback
                    mutateMessage(id: messageID, in: conversationID) { $0.text = fallback }
                }
            }

            var content: [JSONValue] = []
            if !text.isEmpty { content.append(.object(["type": .string("text"), "text": .string(text)])) }
            for (id, tool, arguments) in calls {
                content.append(.object(["type": .string("tool-call"), "toolCallId": .string(id), "toolName": .string(tool.name), "input": arguments]))
            }
            let assistant: JSONValue = .object(["role": .string("assistant"), "content": .array(content)])
            if calls.isEmpty {
                if !content.isEmpty, let convIdx = conversationIndex(for: conversationID) {
                    conversations[convIdx].history.append(assistant)
                }
                return
            }

            var results: [JSONValue] = []
            for (id, tool, arguments) in calls {
                try Task.checkCancellation()
                let allowed: Bool
                if tool.isReadOnly {
                    allowed = true
                } else {
                    markRequestState(.awaitingApproval, requestID: requestID, in: conversationID)
                    MobileHaptics.attentionNeeded()
                    allowed = await withCheckedContinuation { continuation in
                        approvalByConversation[conversationID] = continuation
                        let pending = FlowcyPendingTool(
                            id: id,
                            conversationID: conversationID,
                            requestID: requestID,
                            tool: tool,
                            arguments: arguments
                        )
                        pendingToolByConversation[conversationID] = pending
                        if conversationID == activeConversationID { pendingTool = pending }
                    }
                }
                try Task.checkCancellation()
                setProgress("Running \(tool.name)…", for: conversationID)
                let result: JSONValue
                if JSONUITool.matches(tool.name) {
                    // Drawn by the transcript from the call's arguments; only validation runs here.
                    do {
                        result = .object(["content": .array([.object(["type": .string("text"), "text": .string(try JSONUITool.result(for: arguments, supportsDialog: false))])])])
                    } catch {
                        result = .object(["isError": .bool(true), "content": .array([.object(["type": .string("text"), "text": .string(error.localizedDescription)])])])
                    }
                } else if allowed {
                    do {
                        if !tool.isReadOnly { performedWriteByConversation[conversationID] = true }
                        result = try await tools.call(tool, arguments: arguments)
                        if !tool.isReadOnly && result["isError"]?.boolValue != true {
                            await cloud.refresh()
                            for project in cloud.projects { try? await cloud.loadBoard(project.id) }
                            NotificationCenter.default.post(name: .flowcyDashboardChanged, object: nil)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        result = .object(["isError": .bool(true), "content": .array([.object(["type": .string("text"), "text": .string(error.localizedDescription)])])])
                    }
                } else {
                    result = .object(["isError": .bool(true), "message": .string("The user denied this tool call.")])
                }
                guard generationByConversation[conversationID] == current else { throw CancellationError() }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let output = String(decoding: try encoder.encode(result), as: UTF8.self)
                mutateMessage(id: messageID, in: conversationID) { message in
                    if let callIndex = message.toolCalls?.firstIndex(where: { $0.id == id }) {
                        message.toolCalls?[callIndex].result = output
                        message.toolCalls?[callIndex].isError = result["isError"]?.boolValue == true
                    }
                }
                results.append(.object(["type": .string("tool-result"), "toolCallId": .string(id), "toolName": .string(tool.name), "output": .object(["type": .string("json"), "value": result])]))
            }
            if let convIdx = conversationIndex(for: conversationID) {
                conversations[convIdx].history.append(assistant)
                conversations[convIdx].history.append(.object(["role": .string("tool"), "content": .array(results)]))
                conversations[convIdx].updatedAt = .now
            }
            persist()
        }
        throw FlowcyError.message("The agent reached its tool limit. Send another prompt to continue.")
    }

    private func mutateMessage(id: UUID, in conversationID: UUID, _ mutate: (inout FlowcyChatMessage) -> Void) {
        guard let convIdx = conversationIndex(for: conversationID),
              let msgIdx = conversations[convIdx].messages.firstIndex(where: { $0.id == id }) else { return }
        mutate(&conversations[convIdx].messages[msgIdx])
        conversations[convIdx].updatedAt = .now
        if conversationID == activeConversationID {
            messages = conversations[convIdx].messages
        }
    }

    /// Derives a plain-text summary from `show_ui` tool calls when assistant text is empty.
    static func resolvedOutcomeText(text: String, toolCalls: [ToolCall]?) -> String {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        guard let toolCalls, !toolCalls.isEmpty else { return text }
        var summaries: [String] = []
        for call in toolCalls where JSONUITool.matches(call) {
            let payload = JSONUITool.payload(from: call.input)
            let explicit = payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (explicit?.isEmpty == false ? explicit : nil)
                ?? payload.spec?.plainTextSummary(title: payload.title)
            if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                summaries.append(summary)
            }
        }
        return summaries.joined(separator: "\n\n")
    }

    @discardableResult
    private func persistThrowing() -> Bool {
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

    private func persist() {
        _ = persistThrowing()
    }
}

extension Notification.Name { static let flowcyDashboardChanged = Notification.Name("flowcyDashboardChanged") }
