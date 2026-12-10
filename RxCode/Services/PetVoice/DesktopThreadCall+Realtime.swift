import Foundation
import RxAgentCore
import RxAgentClients
import RxAgentVoice
import RxCodeChatKit
import RxCodeCore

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
        launch.realtimeContext = "You are speaking directly with the user in your ongoing conversation.\n" + persona
        launch.threadInstructions = persona
        launch.recentConversation = AgentConversationProjection.visibleMessages(Array(state.messages.suffix(24))).compactMap { message in
            guard !message.isError, [.user, .assistant].contains(message.role), !message.content.isEmpty else { return nil }
            return .init(role: message.role == .user ? .user : .assistant, text: String(message.content.prefix(1000)))
        }
        return launch
    }
}
