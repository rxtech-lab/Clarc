import AppKit
import Foundation
import Observation
import os
import RxAgentClients
import RxAgentCore
import RxAgentVoice
import RxCodeCore

// MARK: - Companion Sheet Destinations

enum PetSheetDestination: String, Identifiable, Sendable {
    case dailyReport

    var id: String { rawValue }
}

enum PetWindows {
    static let companionID = "pet-companion-window"
    static let settingsID = "pet-settings-window"
}

// MARK: - Process-Global Desktop Pet & Voice Coordinator

@MainActor
@Observable
final class PetController {
    static let shared = PetController()

    let logger = Logger(subsystem: "com.claudework", category: "PetController")

    weak var workspaceManager: WorkspaceManager?

    var configuration: PetConfiguration {
        didSet {
            guard configuration != oldValue else { return }
            configuration.save(to: configurationDefaults)
            handleConfigurationChange(from: oldValue, to: configuration)
        }
    }

    let looks: PetLookStore
    @ObservationIgnored private let configurationDefaults: UserDefaults
    var character: PetCharacter {
        let agent = agentProfile
        var result = look(for: agent).character
        if let agent { result.displayName = agent.displayName }
        return result
    }
    var petState = PetState()
    let reactions = PetReactions()

    func reaction(for agent: AgentProfile?, look: PetLook) -> PetReaction? {
        reactions[(agent?.id.uuidString ?? "companion") + "/" + look.id]
    }

    func react(to text: String, agent: AgentProfile?, in app: AppState, fallback: String) {
        let look = look(for: agent)
        reactions.respond(to: text, key: (agent?.id.uuidString ?? "companion") + "/" + look.id,
                          poses: AvatarPoseDecision.available(extras: look.customPoses), fallback: fallback) { [weak app] in
            if agent != nil { app?.scheduleAgentHubBroadcast() }
        }
    }

    struct ChatEntry: Identifiable {
        let id = UUID()
        let isUser: Bool
        var text: String
    }

    var chatTranscript: [ChatEntry] = []
    var displayedHistory: PetVoiceHistoryStore.Archive?
    var textHistoryID: UUID?
    var isSendingText = false
    @ObservationIgnored var voiceTextReplyBaseline: Set<UUID>?
    @ObservationIgnored var announcedPermissionEventIDs: [String] = []
    @ObservationIgnored var announcedCompletionEventIDs: [String] = []
    @ObservationIgnored var notificationLocalizationTask: Task<Void, Never>?
    @ObservationIgnored private var textResumeSessionID: String?
    @ObservationIgnored private var textConversationID = UUID()
    @ObservationIgnored private var localVoiceWarmupTask: Task<Void, Never>?

    var voiceSession: VoiceSession? {
        didSet { voiceSession?.setMuted(isMuted) }
    }
    @ObservationIgnored let voiceHistoryStore: PetVoiceHistoryStore
    @ObservationIgnored var voiceHistoryBinding: PetVoiceHistoryBinding?
    @ObservationIgnored var realtimeNotifications: PetRealtimeVoiceNotifications?
    var activeVoiceMode: PetVoiceModeKind?
    var voiceConversationTitle: String?
    var voiceCallFailure: String?
    private var startingVoice: UUID?
    private(set) var remoteVoiceCallID: UUID?
    @ObservationIgnored weak var pairedVoiceAudio: PairedVoiceAudioDriver?
    var phoneOwnsAudio: Bool {
        remoteVoiceCallID != nil || DesktopThreadCall.shared.usesPhoneAudio || MobileSyncService.shared.voiceCalls.active != nil
    }
    var hasVoiceSession: Bool { startingVoice != nil || remoteVoiceCallID != nil || isVoiceActive }
    var livePartialUserText: String = ""
    var isLocalUserSpeaking = false
    var toolActivity = PetToolActivity()
    @ObservationIgnored var realtimeToolCueMute: (@Sendable (Bool) -> Void)?
    @ObservationIgnored var toolSoundTask: Task<Void, Never>?
    @ObservationIgnored var toolExpiryTask: Task<Void, Never>?
    @ObservationIgnored lazy var toolSounds = PetToolSoundPlayer()
    @ObservationIgnored lazy var voiceConnectingSounds = PetToolSoundPlayer(loadingSoundName: "Submarine")
    @ObservationIgnored var voiceConnectedSound: NSSound?
    var activeToolDescription: String?
    var isTakingPhoto = false
    var isFacingLeft = false
    @ObservationIgnored lazy var presentation = PetPresentation(controller: self)
    @ObservationIgnored lazy var desktopActions = PetDesktopActions(controller: self)
    @ObservationIgnored lazy var music = PetMusic(controller: self)
    @ObservationIgnored lazy var screenCapture = PetScreenCapture(controller: self)
    var actionStatusOverlayMessage: String?
    var latestDailyReport: PetDailyReport?
    var isGeneratingDailyReport = false
    var isStandaloneSpeaking = false
    var standaloneOutputLevel: Float = 0
    @ObservationIgnored let speechPlayback = PetSpeechPlaybackSignal()

    var settingsTab: PetSettingsView.SettingsTab = .generalAgent
    var isChoosingSpeechVoice = false
    var isMuted: Bool { configuration.isMuted ?? false }
    @ObservationIgnored private(set) var muteGeneration = UUID()
    @ObservationIgnored var voiceStartGeneration = UUID()
    @ObservationIgnored var voiceStopTask: Task<Void, Never>?
    @ObservationIgnored weak var voiceDraftPreview: PetVoiceDraftPreview?

    var activeSheet: PetSheetDestination?
    var alertErrorMessage: String?
    var openWindowAction: ((String) -> Void)?

    // Persistent voice subsystems
    @ObservationIgnored lazy var panelController = PetPanelController(controller: self)
    @ObservationIgnored lazy var standaloneSpeaker: PetStandaloneSpeaker = {
        let speaker = PetStandaloneSpeaker()
        speaker.speechPlayback = speechPlayback
        speaker.outputDeviceUID = { [weak self] in self?.configuration.speakerDeviceUID }
        speaker.onSpeakingStateChanged = { [weak self] speaking, level in
            guard let self else { return }
            self.isStandaloneSpeaking = speaking
            self.standaloneOutputLevel = level
            self.refreshPetState()
        }
        speaker.onFailure = { [weak self] message in
            self?.speechFailureCount += 1
            self?.alertErrorMessage = message
        }
        return speaker
    }()

    @ObservationIgnored lazy var localRecognizer = PetLocalSpeechRecognizer { @MainActor [weak self] in
        let cfg = self?.configuration ?? PetConfiguration()
        return PetLocalSpeechRecognizer.Configuration(
            source: cfg.localSpeechSource,
            localeIdentifier: cfg.speechLocaleIdentifier,
            localModelID: cfg.localSTTModelID,
            onPartialTranscript: { [weak self] text in
                Task { @MainActor [weak self] in
                    self?.livePartialUserText = text
                    self?.refreshPetState()
                }
            },
            onSpeechActivityChanged: { [weak self] speaking in
                Task { @MainActor [weak self] in
                    self?.isLocalUserSpeaking = speaking
                    if speaking {
                        self?.hidePreviousToolCalls()
                        self?.pairedVoiceAudio?.userBeganSpeaking()
                        if let self, !self.phoneOwnsAudio { self.standaloneSpeaker.stop() }
                    }
                    self?.lastInteractionAt = .now
                    self?.refreshPetState()
                }
            }
        )
    }

    var flowcyVoiceClient: FlowcyMediaClient? {
        appState.map { FlowcyMediaClient(auth: $0.rxAuth) }
    }

    @ObservationIgnored lazy var localSynthesizer = PetLocalSpeechSynthesizer { @MainActor [weak self] in
        var config = (self?.configuration ?? PetConfiguration()).speechSynthesisConfiguration(client: self?.flowcyVoiceClient)
        config.onStatusUpdate = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.actionStatusOverlayMessage = status
            }
        }
        return config
    }

    @ObservationIgnored weak var currentHardwareAudioDriver: PetVoiceAudioDriver? {
        didSet { currentHardwareAudioDriver?.setOutputMuted(isMuted) }
    }
    @ObservationIgnored var activePipelineSessionKey: String?
    @ObservationIgnored weak var voiceAppState: AppState?
    @ObservationIgnored var stateSyncTask: Task<Void, Never>?
    @ObservationIgnored var schedulerTask: Task<Void, Never>?
    @ObservationIgnored var bubbleDismissTask: Task<Void, Never>?
    @ObservationIgnored var transientStatusResetTask: Task<Void, Never>?
    @ObservationIgnored var queuedProactiveSpeech: [String] = []
    @ObservationIgnored var announcementTask: Task<Void, Never>?
    @ObservationIgnored var announcementGeneration = UUID()
    @ObservationIgnored var announcementRetryAfter: Date?
    @ObservationIgnored var scheduledReportDeliveries: [UUID: (text: String, speechID: UUID?, acknowledge: @MainActor () async -> Void)] = [:]
    @ObservationIgnored var queuedSpeechIDs: [UUID] = []
    @ObservationIgnored var speechFailureCount = 0
    @ObservationIgnored var lastInteractionAt: Date = .now
    @ObservationIgnored var lastObservedConfirmationIDs: Set<UUID> = []

    init(defaults: UserDefaults = .standard, historyStore: PetVoiceHistoryStore? = nil) {
        self.configurationDefaults = defaults
        self.configuration = PetConfiguration.load(from: defaults)
        self.looks = PetLookStore(defaults: defaults)
        self.voiceHistoryStore = historyStore ?? PetVoiceHistoryStore(directory: PetVoiceHistoryStore.defaultDirectory)
        speechPlayback.setSuppressed(isMuted)
    }

    var appState: AppState? {
        workspaceManager?.frontmostAppState
    }

    var isVoiceActive: Bool {
        guard let lifecycle = voiceSession?.lifecycle else { return false }
        switch lifecycle {
        case .active, .connecting, .paused:
            return true
        case .idle, .stopping, .stopped, .failed:
            return false
        }
    }

    var inputLevel: Float {
        voiceSession?.meters.input ?? 0
    }

    var outputLevel: Float {
        max(voiceSession?.meters.output ?? 0, standaloneOutputLevel)
    }

    // MARK: - Bootstrap & Panel Lifecycle

    func bind(to workspaceManager: WorkspaceManager) {
        self.workspaceManager = workspaceManager
        guard !AppSupport.isTestProcess && !AppSupport.isScreenshotCapture else { return }
        music.refreshConnectionInBackground()
        if configuration.isEnabled {
            panelController.show()
            prepareLocalVoiceIfNeeded()
        }
        startBackgroundMonitorIfNeeded()
    }

    func setPetEnabled(_ enabled: Bool) {
        configuration.isEnabled = enabled
    }

    private func handleConfigurationChange(from old: PetConfiguration, to new: PetConfiguration) {
        if (old.isMuted ?? false) != isMuted {
            muteGeneration = UUID()
            voiceSession?.setMuted(isMuted)
            currentHardwareAudioDriver?.setOutputMuted(isMuted)
            speechPlayback.setSuppressed(isMuted)
            if isMuted {
                voiceSession?.meters.input = 0
                voiceSession?.meters.output = 0
                discardSpokenAnnouncements()
                if !phoneOwnsAudio { standaloneSpeaker.stop() }
                voiceDraftPreview?.stop()
                if !phoneOwnsAudio { voiceConnectingSounds.update(isRunning: false, didFinish: false) }
                voiceConnectedSound?.stop()
            }
        }
        refreshToolSounds()
        if old.isEnabled != new.isEnabled || old.localTTSModelID != new.localTTSModelID
            || old.flowcyVoice != new.flowcyVoice || old.voiceMode != new.voiceMode || old.proactiveMode != new.proactiveMode {
            prepareLocalVoiceIfNeeded()
        }
        if old.isEnabled != new.isEnabled {
            if new.isEnabled {
                if !AppSupport.isTestProcess && !AppSupport.isScreenshotCapture {
                    music.refreshConnectionInBackground()
                    panelController.show()
                    startBackgroundMonitorIfNeeded()
                }
            } else {
                Task { await stopVoice() }
                if !phoneOwnsAudio { standaloneSpeaker.stop() }
                panelController.hide()
            }
        }
        if old.petSize != new.petSize && new.isEnabled {
            panelController.updatePanelLayout()
        }
        if isVoiceActive && (old.voiceMode != new.voiceMode || old.agentProfileId != new.agentProfileId
            || old.conversationLanguageIdentifier != new.conversationLanguageIdentifier) {
            Task { await restartVoiceSession() }
        } else if old.microphoneDeviceUID != new.microphoneDeviceUID || old.speakerDeviceUID != new.speakerDeviceUID {
            Task {
                do {
                    try await currentHardwareAudioDriver?.selectDevices(
                        input: configuration.microphoneDeviceUID, output: configuration.speakerDeviceUID
                    )
                } catch is CancellationError {
                } catch {
                    alertErrorMessage = error.localizedDescription
                }
            }
        }
        if old.customAgent != new.customAgent || old.agentProfileId != new.agentProfileId || old.pinnedProjectId != new.pinnedProjectId
            || old.conversationLanguageIdentifier != new.conversationLanguageIdentifier {
            textResumeSessionID = nil
            textConversationID = UUID()
        }
    }

    private func prepareLocalVoiceIfNeeded() {
        localVoiceWarmupTask?.cancel()
        guard !AppSupport.isTestProcess, !AppSupport.isScreenshotCapture,
              configuration.isEnabled,
              configuration.voiceMode == .localPipeline || configuration.proactiveMode == .voiceAndBubble else { return }
        let synthesizer = localSynthesizer
        localVoiceWarmupTask = Task { await synthesizer.warmUp() }
    }

    // MARK: - Voice Session Control (Codex Realtime & Local Pipeline)

    func toggleVoice() {
        Task {
            if hasVoiceSession {
                await stopVoice()
            } else {
                await startVoice()
            }
        }
    }

    func startVoice(mode overrideMode: PetVoiceModeKind? = nil) async {
        guard !AppSupport.isTestProcess else { return }
        guard !phoneOwnsAudio else { DesktopCallWindowPresenter.shared.show(); return }
        guard DesktopThreadCall.shared.target == nil else {
            alertErrorMessage = "End the thread call before calling your pet."
            return
        }
        guard let boundApp = appState else { return }
        let scope = voiceHistoryScope(in: boundApp)
        let project = resolveTargetProject(in: boundApp)
        let title = character.displayName + " · " + (configuration.pinnedProjectId == nil ? boundApp.activeWorkspace.name : project?.name ?? boundApp.activeWorkspace.name)
        voiceDraftPreview?.stop()
        let generation = UUID()
        startingVoice = generation
        voiceCallFailure = nil
        DesktopThreadCall.shared.clearFailure()
        defer { if startingVoice == generation { startingVoice = nil } }
        voiceStartGeneration = generation
        lastInteractionAt = .now
        if let overrideMode, configuration.voiceMode != overrideMode {
            configuration.voiceMode = overrideMode
        }
        let targetMode = configuration.voiceMode
        if targetMode == .localPipeline { prepareLocalVoiceIfNeeded() }
        await stopVoice(drainAnnouncements: false, invalidatePendingStart: false)
        guard voiceStartGeneration == generation else { return }
        voiceConversationTitle = title
        voiceAppState = boundApp
        standaloneSpeaker.stop()

        if !configuration.isEnabled {
            configuration.isEnabled = true
        }

        actionStatusOverlayMessage = "Connecting \(targetMode.shortTitle)…"
        voiceConnectingSounds.update(isRunning: !isMuted, didFinish: false, outputDeviceUID: configuration.speakerDeviceUID)
        activeToolDescription = nil
        livePartialUserText = ""
        isLocalUserSpeaking = false
        petState.status = .thinking
        petState.mood = .focused

        do {
            let session = try await buildVoiceSession(for: targetMode, audio: makeLocalCallAudio(for: targetMode),
                                                      appState: boundApp, targetProject: project, scope: scope, generation: generation)
            guard voiceStartGeneration == generation else {
                await session.stop()
                return
            }
            self.voiceSession = session
            self.activeVoiceMode = targetMode
            try await session.start()
            guard voiceStartGeneration == generation else {
                if self.voiceSession === session {
                    await stopVoice(drainAnnouncements: false)
                } else {
                    await session.stop()
                }
                return
            }
            if targetMode == .localPipeline {
                actionStatusOverlayMessage = nil
                // The local pipeline has no remote "connected" event; it's live once started.
                playVoiceConnectedSound()
            }
            startVoiceStateSyncLoop(for: session)
            announcementRetryAfter = nil
            startAnnouncementDeliveryIfNeeded()
            refreshPetState()
        } catch {
            guard voiceStartGeneration == generation else { return }
            voiceConnectingSounds.update(isRunning: false, didFinish: false)
            actionStatusOverlayMessage = nil
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            voiceCallFailure = message
            alertErrorMessage = message
            petState.status = .failed
            petState.mood = .concerned
            showBubble(
                PetBubbleMessage(
                    title: "Voice Unavailable",
                    text: message,
                    isProactive: false,
                    action: .openVoiceSettings
                ),
                duration: 10.0
            )
            scheduleTransientMoodReset(after: 5.0)
        }
    }

    func restartVoiceSession() async {
        await startVoice(mode: configuration.voiceMode)
    }

    func startPairedVoice(id: UUID, scope: String, title: String, app: AppState,
                          audio: PairedVoiceAudioDriver, recognizer: (any SpeechRecognizing)? = nil) async throws -> VoiceSession {
        guard !hasVoiceSession, voiceStopTask == nil, voiceHistoryScope(in: app) == scope else { throw VoiceError.invalidState }
        remoteVoiceCallID = id
        pairedVoiceAudio = audio
        voiceStartGeneration = id
        voiceAppState = app
        voiceConversationTitle = title
        voiceCallFailure = nil
        announcementTask?.cancel()
        announcementTask = nil
        let mode = configuration.voiceMode
        do {
            let session = try await buildVoiceSession(for: mode, audio: audio, appState: app,
                                                      targetProject: resolveTargetProject(in: app), scope: scope, generation: id,
                                                      recognizer: recognizer)
            try checkVoiceStartGeneration(id)
            voiceSession = session
            activeVoiceMode = mode
            session.setMuted(isMuted)
            try await session.start()
            try checkVoiceStartGeneration(id)
            startVoiceStateSyncLoop(for: session)
            return session
        } catch {
            if remoteVoiceCallID == id { await stopVoice(drainAnnouncements: false) }
            throw error
        }
    }

    func stopVoice(drainAnnouncements: Bool = true, invalidatePendingStart: Bool = true) async {
        if invalidatePendingStart { voiceStartGeneration = UUID() }
        // Disable capture before any disk or transport await; preserve the user's mute preference.
        voiceSession?.setMuted(true)
        if let voiceStopTask { await voiceStopTask.value; return }
        let task = Task { await self.finishStoppingVoice(drainAnnouncements: drainAnnouncements) }
        voiceStopTask = task
        await task.value
        voiceStopTask = nil
    }

    private func finishStoppingVoice(drainAnnouncements: Bool) async {
        if !phoneOwnsAudio { voiceConnectingSounds.update(isRunning: false, didFinish: false) }
        screenCapture.cancel()
        desktopActions.cancel()
        speechPlayback.reset()
        voiceTextReplyBaseline = nil
        announcementGeneration = UUID()
        announcementTask?.cancel()
        announcementTask = nil
        stateSyncTask?.cancel()
        stateSyncTask = nil
        voiceConnectedSound?.stop()
        voiceConnectedSound = nil
        handlePetToolEvent(nil)
        livePartialUserText = ""
        isLocalUserSpeaking = false
        activeToolDescription = nil
        actionStatusOverlayMessage = nil
        currentHardwareAudioDriver = nil

        let session = voiceSession
        let binding = voiceHistoryBinding
        voiceSession = nil
        voiceConversationTitle = nil
        activeVoiceMode = nil
        voiceHistoryBinding = nil
        realtimeNotifications = nil
        if let session {
            await session.stop()
            if let binding { await persistVoiceHistory(for: session, binding: binding) }
        }
        if let pipelineKey = activePipelineSessionKey, let ideMCP = voiceAppState?.ideMCPServer {
            activePipelineSessionKey = nil
            await ideMCP.release(sessionKey: pipelineKey)
        }
        voiceAppState = nil
        await localSynthesizer.cancelAll()
        if drainAnnouncements, !queuedProactiveSpeech.isEmpty {
            if configuration.isEnabled {
                startAnnouncementDeliveryIfNeeded()
            }
        }
        refreshPetState()
        remoteVoiceCallID = nil
        pairedVoiceAudio = nil
    }

    func toggleMute() {
        configuration.isMuted = !isMuted
        refreshPetState()
    }

    func interruptSpeaking() {
        screenCapture.cancel()
        desktopActions.cancel()
        speechPlayback.reset()
        if !phoneOwnsAudio { standaloneSpeaker.stop() }
        voiceDraftPreview?.stop()
        voiceSession?.interrupt()
        Task { await localSynthesizer.cancelAll() }
        refreshPetState()
    }

    func callScope(forSession sessionKey: String, in app: AppState) -> String? {
        guard appState === app, isSendingText, sessionKey == "pet-chat-\(textConversationID.uuidString.lowercased())",
              let archive = displayedHistory, archive.id == textHistoryID, archive.scope == voiceHistoryScope(in: app) else { return nil }
        return archive.scope
    }

    func sendTextMessage(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSendingText else { return }
        lastInteractionAt = .now
        hidePreviousToolCalls()
        if isVoiceActive, let session = voiceSession {
            voiceTextReplyBaseline = Set(session.transcript.filter { !$0.isUser }.map(\.id))
            do {
                try await session.send(text: trimmed)
            } catch {
                voiceTextReplyBaseline = nil
                alertErrorMessage = error.localizedDescription
            }
            return
        }
        guard let appState else { return }
        isSendingText = true
        let scope = voiceHistoryScope(in: appState)
        if let voiceStopTask { await voiceStopTask.value }
        let archive: PetVoiceHistoryStore.Archive
        do {
            archive = try await voiceHistoryStore.archive(scope: scope)
        } catch {
            isSendingText = false
            alertErrorMessage = error.localizedDescription
            return
        }
        guard self.appState === appState, scope == voiceHistoryScope(in: appState) else {
            isSendingText = false
            return
        }
        if textHistoryID != archive.id {
            textHistoryID = archive.id
            textResumeSessionID = nil
            textConversationID = UUID()
        }
        let conversationID = textConversationID
        let sessionKey = "pet-chat-\(conversationID.uuidString.lowercased())"
        let user = ChatEntry(isUser: true, text: trimmed)
        chatTranscript = [user]
        let petAgent = agentProfile(in: appState)
        react(to: trimmed, agent: petAgent, in: appState, fallback: "thinking")
        let reply = ChatEntry(isUser: false, text: "")
        chatTranscript.append(reply)
        defer {
            isSendingText = false
            handlePetToolEvent(nil)
            Task { await appState.ideMCPServer.release(sessionKey: sessionKey) }
        }
        do {
            let saved = try await voiceHistoryStore.append(scope: scope, conversationID: archive.id, turns: [
                .init(id: user.id, sessionID: conversationID, isUser: true, text: trimmed, receivedAt: .now)
            ])
            showHistory(saved)
            guard self.appState === appState, scope == voiceHistoryScope(in: appState) else { return }
            let setup = try await prepareCustomAgentTurn(
                userText: trimmed, priorConversation: archive.context,
                resumeSessionID: textResumeSessionID, sessionKeyOverride: sessionKey
            )
            for await event in setup.client.send(setup.sendRequest) {
                switch event {
                case .sessionStarted(let info):
                    if conversationID == textConversationID {
                        textResumeSessionID = info.nativeSessionID
                    }
                case .textDelta(let delta):
                    if let index = chatTranscript.firstIndex(where: { $0.id == reply.id }) {
                        chatTranscript[index].text += delta
                    }
                case .turnEnded(let result):
                    handlePetToolEvent(event)
                    if !result.isError, !result.isBackgroundFollowUp,
                       let entry = chatTranscript.first(where: { $0.id == reply.id }) {
                        react(to: entry.text, agent: petAgent, in: appState, fallback: "happy")
                        let saved = try await voiceHistoryStore.append(scope: scope, conversationID: archive.id, turns: [
                            .init(id: reply.id, sessionID: conversationID, isUser: false, text: entry.text, receivedAt: .now)
                        ])
                        showHistory(saved)
                    }
                case .toolCallStarted, .toolCallResult:
                    handlePetToolEvent(event)
                case .failed(let error):
                    alertErrorMessage = error.localizedDescription
                default:
                    break
                }
            }
        } catch {
            alertErrorMessage = error.localizedDescription
        }
    }
}
