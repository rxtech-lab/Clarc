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
    private var stopping = false
    private var lifecycleTask: Task<Void, Never>?
    private var connectingSound: PetToolSoundPlayer?
    var connect: (VoiceSession) async throws -> Void = { try await $0.start() }

    func target(in window: WindowState, app: AppState) -> Target? {
        guard let id = window.currentSessionId, let target = target(for: id, app: app),
              case let .thread(project, _, _, _) = target.conversation, project == window.selectedProject?.id else { return nil }
        return target
    }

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
                                             onTurnStarted: { phoneAudio?.beginAssistantTurn() })
        let engine = PipelineVoiceEngine(recognizer: recognizer, synthesizer: synthesizer.asSDKAdapter(),
                                         responder: responder)
        let session = VoiceSession(engine: engine, audio: audio)
        self.session = session
        if let local = audio as? PetVoiceAudioDriver {
            local.meters = session.meters
            let sound = PetToolSoundPlayer(loadingSoundName: "Submarine")
            connectingSound = sound
            sound.update(isRunning: true, didFinish: false, outputDeviceUID: config.speakerDeviceUID)
        }
        do {
            try await connect(session)
            guard generation == token else { return }
            stopConnectingSound()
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

    func end() async {
        guard generation != nil, !stopping else { return }
        stopping = true
        generation = nil
        stopConnectingSound()
        lifecycleTask?.cancel()
        lifecycleTask = nil
        session?.setMuted(true)
        await session?.stop()
        session = nil
        target = nil
        usesPhoneAudio = false
        stopping = false
    }

    func clearFailure() { failure = nil }

    private func stopConnectingSound() {
        connectingSound?.update(isRunning: false, didFinish: false)
        connectingSound = nil
    }
}
