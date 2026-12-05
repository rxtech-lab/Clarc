#if DEBUG
import Foundation
import RxCodeCore

actor RecordingAgentBackend: AgentBackend {
    nonisolated let provider: AgentProvider
    nonisolated let staticCapabilities: CapabilitySet
    private let take: ReminderRecordingTake
    private let deliver: @MainActor @Sendable (ReminderRecordingTake.Reply) async throws -> Void
    private var streams: [UUID: Task<Void, Never>] = [:]

    init(provider: AgentProvider, take: ReminderRecordingTake,
         deliver: @escaping @MainActor @Sendable (ReminderRecordingTake.Reply) async throws -> Void) {
        self.provider = provider
        self.staticCapabilities = provider.staticCapabilities
        self.take = take
        self.deliver = deliver
    }

    func send(_ request: BackendSendRequest) -> AsyncStream<StreamEvent> {
        let (events, output) = AsyncStream<StreamEvent>.makeStream()
        let thread = request.clientSessionKey
        let id = thread.hasPrefix("pending-") ? request.streamId.uuidString : thread
        streams[request.streamId] = Task {
            defer { output.finish() }
            output.yield(.system(SystemEvent(subtype: "init", sessionId: id, tools: nil,
                                             model: request.model, claudeCodeVersion: nil)))
            do {
                let reply = try await take.reply(thread: thread, prompt: request.prompt)
                let messageID = UUID().uuidString
                // The normal stream reducer and mobile delta path drive the filmed text.
                for word in reply.text.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
                    try await Task.sleep(for: .milliseconds(34))
                    output.yield(.textDelta((word.offset == 0 ? "" : " ") + word.element))
                }
                output.yield(.assistant(AssistantMessage(id: messageID, role: "assistant", content: [.text(reply.text)], usage: nil)))
                try Task.checkCancellation()
                try await deliver(reply)
                output.yield(.result(ResultEvent(durationMs: nil, totalCostUsd: 0, sessionId: id,
                                                 isError: false, totalTurns: 1, usage: nil, contextWindow: nil)))
            } catch is CancellationError {
                return
            } catch {
                output.yield(.user(UserMessage(toolUseId: nil, content: error.localizedDescription, isError: true)))
                output.yield(.result(ResultEvent(durationMs: nil, totalCostUsd: 0, sessionId: id,
                                                 isError: true, totalTurns: 1, usage: nil, contextWindow: nil)))
            }
        }
        output.onTermination = { [weak self] reason in
            if case .cancelled = reason { Task { await self?.cancel(streamId: request.streamId) } }
        }
        return events
    }

    func cancel(streamId: UUID) { streams.removeValue(forKey: streamId)?.cancel() }
    func finalize(streamId: UUID) { streams.removeValue(forKey: streamId) }
}
#endif
