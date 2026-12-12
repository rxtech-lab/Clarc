import Foundation
import RxCodeCore
import os

extension ACPService {
    func runPrompt(
        key: String,
        streamId: UUID,
        agentSessionId: String,
        prompt: String,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) async throws {
        // Flip the gate AFTER any optional `session/set_config_option`
        // exchange so we don't accept stray updates before the prompt is
        // actually in flight.
        try Task.checkCancellation()
        guard sessions[key]?.currentStreamId == streamId else { throw ACPError.streamClosed }
        let requestId = nextRequestId(key: key)
        mutateSession(key) {
            $0.activePromptRequestIds = [requestId]
            $0.latestPromptResult = nil
            $0.latestPromptError = nil
            $0.acceptingUpdates = true
        }
        publishSteeringAvailability(key: key)
        let frame: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .number(Double(requestId)),
            "method": .string("session/prompt"),
            "params": .object(["sessionId": .string(agentSessionId), "prompt": Self.textPrompt(prompt)])
        ])
        do {
            try writeFrame(key: key, frame: frame)
        } catch {
            mutateSession(key) {
                $0.activePromptRequestIds.remove(requestId)
                $0.acceptingUpdates = false
            }
            await waitForSteeringResponse(key: key)
            throw error
        }

        let promptResult: JSONValue
        do {
            promptResult = try await withCheckedThrowingContinuation { completion in
                guard let entry = sessions[key] else {
                    completion.resume(throwing: ACPError.streamClosed)
                    return
                }
                if entry.activePromptRequestIds.isEmpty {
                    if let error = entry.latestPromptError {
                        completion.resume(throwing: error)
                    } else {
                        completion.resume(returning: entry.latestPromptResult ?? .null)
                    }
                } else {
                    mutateSession(key) { $0.promptCompletion = completion }
                }
            }
        } catch {
            await waitForSteeringResponse(key: key)
            throw error
        }
        await waitForSteeringResponse(key: key)

        let stopReason = promptResult.objectValue?["stopReason"]?.stringValue ?? "end_turn"
        continuation.yield(.result(ResultEvent(
            durationMs: nil,
            totalCostUsd: nil,
            sessionId: agentSessionId,
            isError: stopReason == "refusal",
            totalTurns: nil,
            usage: nil,
            contextWindow: nil
        )))
    }

    func heartbeatTick(displayName: String, elapsed: Int, launchKind: String) {
        let hint = launchKind == "npx"
            ? " (npx cold-start is ~10s; first run may install the package)"
            : ""
        logger.notice("[ACP] still waiting for \(displayName, privacy: .public) response after \(elapsed)s\(hint, privacy: .public)")
    }
}
