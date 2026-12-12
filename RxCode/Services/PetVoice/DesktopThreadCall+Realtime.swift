import Foundation
import RxAgentCore
import RxAgentClients
import RxAgentVoice
import RxCodeChatKit
import RxCodeCore

/// The call owns a temporary listener, but tools belong to the agent's conversation.
/// Recheck ownership before dispatch so a stale call cannot become an unrestricted thread.
@MainActor
final class AgentVoiceTools: IDEToolHandling {
    private weak var app: AppState?
    private let agentID: UUID
    private let workspaceID: String
    private let generation = DesktopThreadCall.shared.generation

    init(app: AppState, agentID: UUID) {
        self.app = app
        self.agentID = agentID
        workspaceID = app.activeWorkspace.id
    }

    private func owner(_ key: String) -> AppState? {
        guard let app, app.activeWorkspace.id == workspaceID else { return nil }
        let id = app.resolveCurrentSessionId(key)
        guard app.allSessionSummaries.contains(where: { $0.id == id && $0.projectId == agentID && !$0.isArchived }),
              app.agentContext(forSession: key)?.agent.id == agentID,
              app.agentToolRole(forSession: key) == .mainAgent else { return nil }
        return app
    }

    func ideAvailableTools(forSession sessionKey: String) async -> [IDETool] {
        await owner(sessionKey)?.ideAvailableTools(forSession: sessionKey) ?? []
    }

    func ideHandleToolCall(name: String, arguments: RxCodeCore.JSONValue, sessionKey: String) async throws -> RxCodeCore.JSONValue {
        guard let app = owner(sessionKey) else {
            throw IDEToolError.notSupported("This agent conversation is no longer available.")
        }
        if name == IDEToolRegistry.callUserTool.name, let generation {
            return try await app.handleCallUser(arguments: arguments, sessionKey: sessionKey, voiceGeneration: generation)
        }
        return try await app.ideHandleToolCall(name: name, arguments: arguments, sessionKey: sessionKey)
    }
}

extension DesktopThreadCall {
    func realtimeSession(app: AppState, projectID: UUID, thread: String, agent: AgentProfile,
                         config: PetConfiguration, audio: any VoiceAudioDriver,
                         onToolStarted: @escaping @MainActor @Sendable () -> Void) -> VoiceSession {
        let hardware = audio as? PetVoiceAudioDriver
        let phone = audio as? PairedVoiceAudioDriver
        let transport = hardware != nil || phone != nil ? config.codexTransport : .websocket
        let device = transport == .webRTC && hardware != nil ? PetRTCDevice() : nil
        let relay = transport == .webRTC && phone != nil ? PairedVoiceAudioDevice() : nil
        phone?.realtimeRelay = relay
        hardware?.suppressesCaptureDuringPlayback = false
        hardware?.realtimeDevice = device
        var engine = PetCodexRealtimeEngine(
            prepareLaunch: {
                try await app.prepareAgentVoiceLaunch(projectID: projectID, thread: thread, agent: agent, transport: transport)
            },
            releaseIDEMCP: { key in await app.ideMCPServer.release(sessionKey: key) },
            onLevels: { input, output in
                guard device != nil else { return }
                Task { @MainActor in
                    hardware?.meters?.input = input
                    hardware?.meters?.output = output
                }
            }, onConnected: {}, onToolEvent: { event in
                if case .toolCallStarted(_, _)? = event { await onToolStarted() }
            },
            bindWebRTCMuteHandler: { setter in
                if relay != nil {
                    // The phone driver gates capture before feeding the software microphone.
                    setter(false)
                } else {
                    Task { @MainActor in hardware?.captureDidChange = { setter(!$0) } }
                }
            },
            notifications: PetRealtimeVoiceNotifications(), waitForMediaConnection: true
        )
        if device != nil || relay != nil {
            engine.makePeer = { CodexRealtimePeer(device: device, pairedDevice: relay, onStateChange: $0) }
        }
        return VoiceSession(engine: engine, audio: audio)
    }
}

extension AppState {
    func prepareAgentVoiceLaunch(projectID: UUID, thread: String, agent: AgentProfile,
                                 transport: CodexRealtimeTransportPreference) async throws -> PetCodexRealtimeEngine.LaunchParameters {
        let id = resolveCurrentSessionId(thread)
        guard let summary = allSessionSummaries.first(where: { $0.id == id && $0.projectId == projectID && !$0.isArchived }),
              var project = sessionProject(id: projectID), agent.owns(projectId: projectID) else {
            throw VoiceError.unavailable("This agent conversation is no longer available.")
        }
        try await ensureAgentWorkingDirectory(agent)
        await hydrateSessionIfNeeded(summary: summary, project: project)
        try Task.checkCancellation()
        if let path = summary.worktreePath { project.path = path }
        var launch = try await PetController.shared.prepareCodexRealtimeLaunch(
            appState: self, project: project, transport: transport, threadID: id, toolRole: agentToolRole(forSession: id)
        )
        let state = stateForSession(id)
        let persona = agentPromptContext(projectId: projectID, sessionKey: id, provider: .codex,
                                         model: launch.model, hasIDETools: launch.idePort != nil, forVoiceCall: true)
        launch.includesIDEToolEvents = true
        // The speaking model hands work to Codex, which owns the MCP connection.
        let handoff = """
        You are speaking directly with the user. For actions, including calling the user back, scheduling tasks, saving memories and taking notes, delegate the request to the backing Codex thread with the user's exact details. It executes the tool instructions below. Wait for its result before reporting success.

        """
        let limit = PetController.realtimeVoiceContextLimit
        let historyReserve = state.messages.isEmpty ? 0 : 1500
        launch.realtimeContext = String((handoff + persona).prefix(limit - historyReserve))
        launch.threadInstructions = persona
        var remaining = limit - launch.realtimeContext.count
        for message in AgentConversationProjection.visibleMessages(Array(state.messages.suffix(24))).reversed() {
            guard remaining > 0 else { break }
            guard !message.isError, [.user, .assistant].contains(message.role), !message.content.isEmpty else { continue }
            let text = String(message.content.prefix(min(remaining, 1000)))
            launch.recentConversation.append(.init(role: message.role == .user ? .user : .assistant, text: text))
            remaining -= text.count
        }
        launch.recentConversation.reverse()
        return launch
    }
}
