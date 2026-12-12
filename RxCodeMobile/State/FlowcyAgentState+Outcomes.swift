import Foundation
import RxCodeCore

extension FlowcyAgentState {
    /// Fetches outcomes retained while the phone was offline and delivers each one
    /// into its originating conversation, saving to disk before acknowledging receipt.
    func syncPendingOutcomes() async {
        guard let accountID = activeAccountID else { return }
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
        guard let accountID = activeAccountID, outcome.accountID == accountID else { return false }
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
}
