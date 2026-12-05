import Foundation
import RxAgentCore
import RxAgentVoice
import RxCodeCore

/// Local speech has its own provider session and in-memory replay history for the duration of the call.
@MainActor
final class ThreadVoiceResponder: VoiceResponder {
    private weak var app: AppState?
    private let projectID: UUID
    private let threadID: String
    private let provider: RxCodeCore.AgentProvider
    private let onTurnStarted: () -> Void
    private let onToolStarted: () -> Void
    private let callKey = UUID().uuidString
    private var nativeID: String?
    private var history: [ChatMessage] = []
    private var turn: Task<Void, Never>?
    private var closed = false

    init(app: AppState, projectID: UUID, threadID: String, provider: RxCodeCore.AgentProvider, onTurnStarted: @escaping () -> Void = {},
         onToolStarted: @escaping () -> Void = {}) {
        self.app = app
        self.projectID = projectID
        self.threadID = threadID
        self.provider = provider
        self.onToolStarted = onToolStarted
        self.onTurnStarted = onTurnStarted
    }

    func respond(to text: String) async throws -> AsyncStream<AgentEvent> {
        await cancel()
        guard !closed, let app else { throw VoiceError.invalidState }
        onTurnStarted()
        let (stream, output) = AsyncStream<AgentEvent>.makeStream()
        let task = Task {
            defer { output.finish() }
            do {
                let reply = try await spokenReply(to: text, app: app)
                try Task.checkCancellation()
                history.append(ChatMessage(role: .user, content: text))
                history.append(ChatMessage(role: .assistant, content: reply))
                output.yield(.textDelta(reply))
            } catch {
                if !Task.isCancelled { output.yield(.failed(.agentReported(error.localizedDescription))) }
            }
        }
        turn = task
        output.onTermination = { reason in if case .cancelled = reason { task.cancel() } }
        return stream
    }

    private func spokenReply(to text: String, app: AppState) async throws -> String {
        let id = app.resolveCurrentSessionId(threadID)
        guard let summary = app.allSessionSummaries.first(where: { $0.id == id && $0.projectId == projectID && !$0.isArchived }),
              let project = app.sessionProject(id: projectID) else { throw VoiceError.invalidState }
        await app.hydrateSessionIfNeeded(summary: summary, project: project)
        let state = app.stateForSession(id)
        guard (state.agentProvider ?? summary.agentProvider) == provider else {
            throw VoiceError.unavailable("This conversation’s agent has changed.")
        }
        let cwd = state.worktreePath ?? summary.worktreePath ?? project.path
        let mode = state.permissionMode ?? summary.permissionMode ?? app.permissionMode
        let sendMode = state.planMode == true ? RxCodeCore.PermissionMode.plan : mode
        let streamID = UUID()
        let preflight = await app.resolveStreamPreflight(
            streamId: streamID, prompt: text, cwd: cwd, cliSessionId: nativeID, sessionKey: id,
            ideAllocationKey: callKey, agentProvider: provider, model: state.model ?? summary.model,
            effort: state.effort(fallingBackTo: summary.effort), permissionMode: sendMode, registerMode: mode,
            projectId: projectID, includeIDEMCP: true, includePriorContext: false, streamStart: .now
        )
        let hooks = provider == .claudeCode && !sendMode.skipsHookPipeline
            ? try await app.permission.writeHookSettingsFile() : nil
        try Task.checkCancellation()
        let backend = app.backend(for: provider)
        var backendKey = callKey
        #if DEBUG
        if app.reminderRecordingTake != nil { backendKey = id }
        #endif
        let request = BackendSendRequest(
            streamId: streamID, prompt: preflight.resolvedPrompt, cwd: cwd, sessionId: nativeID,
            model: preflight.resolvedModel, effort: preflight.resolvedEffort, permissionMode: preflight.resolvedSendMode,
            planMode: sendMode == .plan, hookSettingsPath: hooks, mcpClaudeConfigPath: preflight.mcpClaudeConfigPath,
            extraSystemPrompt: preflight.extraSystemPrompt, mcpCodexOverrides: preflight.mcpCodexOverrides,
            acpMCPServers: preflight.acpMCPServers, acpSpec: preflight.acpSpec, clientSessionKey: backendKey,
            mcpServers: preflight.mcpRecords, ideBridgeCommand: preflight.ideBridgeCommand,
            history: state.messages + history, toolPolicy: preflight.toolPolicy, inProcessTools: preflight.inProcessTools
        )
        let events: AsyncStream<StreamEvent>
        if let early = preflight.earlyStream { events = early } else { events = await backend.send(request) }
        do {
            var buffer = AgentTurnBuffer()
            for await event in events {
                try Task.checkCancellation()
                if case .system(let info) = event, let sid = info.sessionId {
                    await app.permission.registerSession(sid: sid, projectKey: cwd, mode: mode)
                }
                if case .result(let result) = event, !result.isTaskNotification {
                    guard !result.isError, !buffer.finalText.isEmpty else {
                        let detail = await backend.consumeStderr(for: streamID) ?? buffer.failure
                        throw VoiceError.unavailable(detail ?? "The agent could not finish this voice turn.")
                    }
                    if !result.sessionId.isEmpty { nativeID = result.sessionId }
                    await backend.finalize(streamId: streamID)
                    return buffer.finalText
                }
                let previousCount = buffer.toolCalls.count
                _ = buffer.receive(event)
                if buffer.toolCalls.count > previousCount { onToolStarted() }
            }
            throw VoiceError.unavailable("The call ended before the agent replied.")
        } catch {
            await backend.cancel(streamId: streamID)
            await backend.finalize(streamId: streamID)
            throw error
        }
    }

    func cancel() async {
        let task = turn
        turn = nil
        task?.cancel()
        await task?.value
    }

    func close() async {
        closed = true
        await cancel()
        await app?.ideMCPServer.release(sessionKey: callKey)
        if provider == .acp { await app?.acp.killSession(key: callKey) }
        nativeID = nil
        history.removeAll()
    }
}
