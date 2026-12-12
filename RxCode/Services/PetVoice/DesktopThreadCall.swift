import Foundation
import RxAgentVoice
import RxCodeCore
import RxCodeSync

@MainActor @Observable
final class DesktopThreadCall {
    static let shared = DesktopThreadCall()

    struct Target: Equatable {
        let conversation: VoiceCallConversation
        let title: String
        let projectName: String
    }

    private(set) var target: Target?
    private(set) var session: VoiceSession?
    private(set) var failure: String?
    private(set) var usesPhoneAudio = false
    private(set) var generation: UUID?
    private var localResponder: ThreadVoiceResponder?
    private var stopping = false
    private var callback: (@MainActor () async -> Void)?
    private var lifecycleTask: Task<Void, Never>?
    private var connectingSound: PetToolSoundPlayer?
    var connect: (VoiceSession) async throws -> Void = { try await $0.start() }

    func target(for sessionKey: String, app: AppState) -> Target? {
        let id = app.resolveCurrentSessionId(sessionKey)
        guard !id.hasPrefix("pending-"), let summary = app.allSessionSummaries.first(where: { $0.id == id }),
              !summary.isArchived, let project = app.sessionProject(id: summary.projectId) else { return nil }
        let provider = app.sessionStates[id]?.agentProvider ?? summary.agentProvider
        let model = app.sessionStates[id]?.model ?? summary.model ?? ""
        guard !app.localStudioKind(model, provider: provider).isStudio else { return nil }
        return Target(conversation: .thread(projectID: project.id, sessionID: id, provider: provider, workspaceID: app.activeWorkspace.id),
                      title: summary.title, projectName: project.name)
    }

    func start(_ target: Target, app: AppState, audio: any VoiceAudioDriver, configuration: PetConfiguration? = nil,
               recognizer: (any SpeechRecognizing)? = nil,
               present: (() -> Void)? = nil) async {
        guard generation == nil, !stopping, case let .thread(project, thread, provider, workspace) = target.conversation,
              workspace == nil || workspace == app.activeWorkspace.id else { return }
        let token = UUID()
        generation = token
        self.target = target
        usesPhoneAudio = audio is PairedVoiceAudioDriver
        failure = nil
        present?()
        let config = configuration ?? PetController.shared.configuration
        let playToolCue: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, generation == token, self.session?.isMuted == false,
                  (configuration ?? PetController.shared.configuration).playsToolSounds else { return }
            if let local = audio as? PetVoiceAudioDriver { local.playToolCue() }
            if let phone = audio as? PairedVoiceAudioDriver { phone.playToolCue() }
        }
        let session: VoiceSession
        if let agent = app.agentProfile(id: project), app.agentConversationSummary(agent)?.id == thread,
           agent.voiceMode == .codexRealtime {
            session = realtimeSession(app: app, projectID: project, thread: thread, agent: agent,
                                      config: config, audio: audio, onToolStarted: playToolCue)
        } else {
            session = localSession(app: app, project: project, thread: thread, provider: provider,
                                   config: config, audio: audio, recognizer: recognizer, onToolStarted: playToolCue)
        }
        self.session = session
        if let local = audio as? PetVoiceAudioDriver {
            PetController.shared.pauseAnnouncementsForThreadCall()
            local.meters = session.meters
            let sound = PetToolSoundPlayer(loadingSoundName: "AgentConnecting")
            local.beforeCaptureStarts = { [weak self] in
                guard self?.generation == token else { return }
                await self?.stopConnectingSound()
            }
            connectingSound = sound
            sound.update(isRunning: true, didFinish: false, outputDeviceUID: config.speakerDeviceUID)
        }
        do {
            try await connect(session)
            guard generation == token else { return }
            await stopConnectingSound()
            guard generation == token else { return }
            if session.lifecycle == .active, let local = audio as? PetVoiceAudioDriver {
                local.playConnectedCue()
            }
            lifecycleTask = Task { @MainActor [weak self] in
                for await lifecycle in Observations({ session.lifecycle }) {
                    guard !Task.isCancelled, let self, generation == token else { return }
                    switch lifecycle {
                    case .failed(let error):
                        failure = error.localizedDescription
                        await end()
                        return
                    case .stopped:
                        await end()
                        return
                    default: break
                    }
                }
            }
        } catch {
            guard generation == token else { return }
            failure = error.localizedDescription
            await end()
        }
    }

    private func localSession(app: AppState, project: UUID, thread: String, provider: AgentProvider,
                              config: PetConfiguration, audio: any VoiceAudioDriver,
                              recognizer: (any SpeechRecognizing)?, onToolStarted: @escaping () -> Void) -> VoiceSession {
        let phoneAudio = audio as? PairedVoiceAudioDriver
        let recognizer = recognizer ?? PetLocalSpeechRecognizer {
            .init(source: config.localSpeechSource, localeIdentifier: config.speechLocaleIdentifier,
                  localModelID: config.localSTTModelID, onSpeechActivityChanged: { speaking in
                      if speaking, let phoneAudio { Task { @MainActor in phoneAudio.userBeganSpeaking() } }
                  })
        }
        let synthesis = config.speechSynthesisConfiguration(client: FlowcyMediaClient(auth: app.rxAuth))
        let synthesizer = PetLocalSpeechSynthesizer { synthesis }
        let responder = ThreadVoiceResponder(app: app, projectID: project, threadID: thread, provider: provider,
                                             onTurnStarted: { phoneAudio?.beginAssistantTurn() },
                                             onToolStarted: onToolStarted)
        localResponder = responder
        let engine = PipelineVoiceEngine(recognizer: recognizer, synthesizer: synthesizer.asSDKAdapter(),
                                         responder: responder)
        return VoiceSession(engine: engine, audio: audio)
    }

    /// Only one callback can follow a live conversation, even on a tool retry.
    func queueCallback(_ action: @escaping @MainActor () async -> Void) -> Bool {
        guard generation != nil, callback == nil else { return false }
        callback = action
        return true
    }

    func end() async {
        guard generation != nil, !stopping else { return }
        stopping = true
        generation = nil
        await stopConnectingSound()
        lifecycleTask?.cancel()
        lifecycleTask = nil
        session?.setMuted(true)
        await session?.stop()
        await localResponder?.close()
        localResponder = nil
        session = nil
        target = nil
        usesPhoneAudio = false
        let callback = self.callback
        self.callback = nil
        stopping = false
        if let callback { Task { await callback() } }
        PetController.shared.startAnnouncementDeliveryIfNeeded()
    }

    func clearFailure() { failure = nil }

    private func stopConnectingSound() async {
        let sound = connectingSound
        connectingSound = nil
        await sound?.stopLoadingSound()
    }
}
