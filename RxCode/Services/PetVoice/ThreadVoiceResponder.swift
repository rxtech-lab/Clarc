import Foundation
import RxAgentCore
import RxAgentVoice
import RxCodeCore
import RxCodeSync

/// Speech uses the same thread, model, queue and approval handlers as typed input.
@MainActor
final class ThreadVoiceResponder: VoiceResponder {
    private weak var app: AppState?
    private let projectID: UUID
    private let threadID: String
    private let provider: RxCodeCore.AgentProvider
    private let onTurnStarted: () -> Void
    private var waiting: Task<Void, Never>?

    init(app: AppState, projectID: UUID, threadID: String, provider: RxCodeCore.AgentProvider, onTurnStarted: @escaping () -> Void = {}) {
        self.app = app
        self.projectID = projectID
        self.threadID = threadID
        self.provider = provider
        self.onTurnStarted = onTurnStarted
    }

    func respond(to text: String) async throws -> AsyncStream<AgentEvent> {
        onTurnStarted()
        guard let app else { throw VoiceError.invalidState }
        let id = app.resolveCurrentSessionId(threadID)
        guard let summary = app.allSessionSummaries.first(where: { $0.id == id && $0.projectId == projectID }),
              let project = app.sessionProject(id: projectID),
              (app.sessionStates[id]?.agentProvider ?? summary.agentProvider) == provider else {
            throw VoiceError.unavailable("This conversation or its selected agent has changed.")
        }
        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = id
        window.sessionAgentProvider = provider
        window.sessionPermissionMode = app.sessionStates[id]?.permissionMode ?? summary.permissionMode
        window.sessionPlanMode = app.sessionStates[id]?.planMode ?? false
        guard let streamID = await app.sendPrompt(text, displayText: text, voiceProvider: provider, in: window) else {
            throw VoiceError.unavailable("The spoken turn could not start in this conversation.")
        }
        try Task.checkCancellation()
        let (stream, output) = AsyncStream<AgentEvent>.makeStream()
        let task = Task { @MainActor in
            defer { output.finish() }
            let completion = await withTaskCancellationHandler {
                guard !Task.isCancelled else { return nil as AppState.StreamCompletion? }
                return await app.awaitStreamCompletion(streamId: streamID, timeout: 3600, acceptsPartial: false)
            } onCancel: {
                Task { @MainActor in app.streamCompletionWaiters.removeValue(forKey: streamID)?.resume(with: nil) }
            }
            guard !Task.isCancelled else { return }
            guard let completion, completion.sessionId == app.resolveCurrentSessionId(id) else {
                output.yield(.failed(.agentReported("The spoken turn ended without a response.")))
                return
            }
            if let error = completion.error { output.yield(.failed(.agentReported(error))) }
            else if !completion.assistantText.isEmpty { output.yield(.textDelta(completion.assistantText)) }
        }
        waiting = task
        output.onTermination = { _ in task.cancel() }
        return stream
    }

    func cancel() async {
        // Interruption stops speaking. The accepted chat turn and any approval
        // already shown in the thread continue through their normal lifecycle.
        waiting?.cancel()
        waiting = nil
    }
}
