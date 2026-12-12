import Foundation
import RxAgentVoice
import RxCodeCore
import RxCodeSync
import os

/// Owns the software audio device, the paired peer, and the voice session for one host call.
@MainActor
final class DesktopPairedCall {
    private weak var workspaces: WorkspaceManager?
    private weak var host: DesktopVoiceCallHost?
    private weak var sync: MobileSyncService?
    private let recognizer: (any SpeechRecognizing)?
    private var id: UUID?
    private var audio: PairedVoiceAudioDriver?
    private var peer: PairedVoicePeer?
    private var relay: VoiceCallMedia.Relay?
    private var deadline: Task<Void, Never>?
    private var sessionTask: Task<Void, Never>?
    private var phoneReady = false
    #if DEBUG
    private var greetedRecordingCall: UUID?
    #endif
    private let thread = DesktopThreadCall.shared
    private let pet = PetController.shared

    init(workspaces: WorkspaceManager, host: DesktopVoiceCallHost, sync: MobileSyncService, recognizer: (any SpeechRecognizing)?) {
        self.workspaces = workspaces
        self.host = host
        self.sync = sync
        self.recognizer = recognizer
    }

    var available: Bool {
        id == nil && !pet.hasVoiceSession && thread.target == nil && !pet.isStandaloneSpeaking && pet.voiceDraftPreview?.isPlaying != true
    }

    var petTarget: VoiceCallTarget? {
        guard let app = workspaces?.frontmostAppState else { return nil }
        return petTarget(in: app)
    }

    private func petTarget(in app: AppState) -> VoiceCallTarget {
        let scope = pet.voiceHistoryScope(in: app)
        let location = pet.configuration.pinnedProjectId == nil ? app.activeWorkspace.name : pet.resolveTargetProject(in: app)?.name ?? app.activeWorkspace.name
        return VoiceCallTarget(conversation: .pet(scope: scope), title: pet.character.displayName + " · " + location)
    }

    func resolve(_ conversation: VoiceCallConversation) -> (AppState, String)? {
        guard let workspaces else { return nil }
        var match: (AppState, String)?
        for app in workspaces.loadedAppStates {
            switch conversation {
            case .pet(let scope):
                if pet.voiceHistoryScope(in: app) == scope { return (app, petTarget(in: app).title) }
            case .thread(_, let id, _, _):
                guard let scoped = conversation.inWorkspace(app.activeWorkspace.id),
                      let target = thread.target(for: id, app: app), target.conversation == scoped else { continue }
                // An older phone cannot distinguish two workspace copies of a native thread.
                guard match == nil else { return nil }
                match = (app, target.title)
            }
        }
        return match
    }

    func changed(_ state: VoiceCallState) {
        let invite = state.invitation
        switch state.phase {
        case .ringing:
            break
        case .ended:
            if id == invite.id { stop(invite) }
        case .accepted(let endpoint):
            guard id == nil, let (app, _) = resolve(invite.conversation), available else { host?.end(invite.id, reason: .busy); return }
            id = invite.id
            phoneReady = false
            let audio = PairedVoiceAudioDriver()
            self.audio = audio
            armDeadline(invite.id)
            sessionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let relay = await Self.turnCredentials(id: invite.id, auth: app.rxAuth)
                    guard id == invite.id, !Task.isCancelled else { return }
                    self.relay = relay
                    let peer = try PairedVoicePeer(factory: audio.device.makeFactory, relay: relay, signal: { [weak self] signal in
                        self?.send(signal, invite: invite, endpoint: endpoint)
                    }, changed: { [weak self] status in
                        guard let self, id == invite.id else { return }
                        switch status {
                        case .connected:
                            deadline?.cancel()
                            #if DEBUG
                            if invite.origin == .agent, app.reminderRecordingTake != nil,
                               case .thread(_, ReminderRecording.monitorThread, _, _) = invite.conversation,
                               greetedRecordingCall != invite.id, let session = thread.session {
                                greetedRecordingCall = invite.id
                                Task { @MainActor [weak self] in
                                    guard self?.id == invite.id, session.lifecycle == .active else { return }
                                    try? await session.send(text: "Report the reminder finding.")
                                }
                            }
                            #endif
                        case .disconnected: armDeadline(invite.id)
                        case .failed, .closed: host?.end(invite.id, reason: .failed)
                        default: break
                        }
                    })
                    self.peer = peer
                    peer.setSending(true)
                    let session: VoiceSession
                    switch invite.conversation {
                    case .thread(let project, _, _, _):
                        let target = DesktopThreadCall.Target(conversation: invite.conversation, title: invite.title,
                                                              projectName: app.sessionProject(id: project)?.name ?? "")
                        await thread.start(target, app: app, audio: audio, recognizer: recognizer)
                        guard thread.target == target, let active = thread.session, active.lifecycle == .active else { throw VoiceError.invalidState }
                        session = active
                    case .pet(let scope):
                        session = try await pet.startPairedVoice(id: invite.id, scope: scope, title: invite.title, app: app,
                                                                 audio: audio, recognizer: recognizer)
                    }
                    guard id == invite.id, !Task.isCancelled else { return }
                    if phoneReady { try await peer.offer(relay: relay) }
                    for await lifecycle in Observations({ session.lifecycle }) {
                        guard !Task.isCancelled, id == invite.id else { return }
                        switch lifecycle {
                        case .failed: host?.end(invite.id, reason: .failed); return
                        case .stopped: host?.end(invite.id, reason: .hungUp); return
                        default: break
                        }
                    }
                } catch { if id == invite.id { host?.end(invite.id, reason: .failed) } }
            }
        }
    }

    func receive(_ media: VoiceCallMedia, from sender: String, state: VoiceCallState) {
        guard let sync, id == media.id, media.matches(state, sender: sender, local: sync.localPublicKeyHex) else { return }
        switch media.signal {
        case .ready: phoneReady = true
        case .offer: return
        default: break
        }
        guard let peer else { return }
        Task { [weak self] in
            guard let self, id == media.id else { return }
            do {
                switch media.signal {
                case .ready:
                    guard thread.session?.lifecycle == .active || pet.voiceSession?.lifecycle == .active else { return }
                    try await peer.offer(relay: relay)
                default: try await peer.apply(media.signal)
                }
            } catch { if id == media.id { host?.end(media.id, reason: .failed) } }
        }
    }

    private func send(_ signal: VoiceCallMedia.Signal, invite: VoiceCallInvitation, endpoint: String) {
        Task { [weak self] in
            guard let self, id == invite.id, host?.active?.phase == .accepted(endpoint: endpoint) else { return }
            await sync?.send(.voiceCallMedia(.init(id: invite.id, host: invite.host, endpoint: endpoint, signal: signal)), toHex: endpoint)
        }
    }

    private func armDeadline(_ call: UUID) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, id == call else { return }
            host?.end(call, reason: .failed)
        }
    }

    private func stop(_ invite: VoiceCallInvitation) {
        deadline?.cancel()
        sessionTask?.cancel()
        deadline = nil
        sessionTask = nil
        peer?.setSending(false)
        audio?.stop()
        peer?.close()
        audio?.device.shutdown()
        peer = nil
        audio = nil
        relay = nil
        Task { [weak self] in
            guard let self, id == invite.id else { return }
            if case .pet = invite.conversation, pet.remoteVoiceCallID == id { await pet.stopVoice(drainAnnouncements: false) }
            // The thread target keeps media busy until teardown finishes. Release
            // this device before the thread can run a requested callback.
            id = nil
            if case .thread = invite.conversation, thread.usesPhoneAudio { await thread.end() }
        }
    }

    /// The issuer is fixed by the build, independent of a peer's advertised relay URL.
    private static func turnCredentials(id: UUID, auth: RxAuthService) async -> VoiceCallMedia.Relay? {
        guard let token = await auth.accessToken() else { return nil }
        struct Response: Decodable { let urls: [String]; let username: String; let credential: String; let expiresAt: TimeInterval }
        #if DEBUG
        let endpoint = URL(string: "http://localhost:8787/voice/turn")!
        #else
        let endpoint = URL(string: "https://relaycode.rxlab.app/voice/turn")!
        #endif
        var request = URLRequest(url: endpoint, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["callID": id.uuidString])
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let value = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
        return .init(urls: value.urls, username: value.username, credential: value.credential,
                     expiresAt: Date(timeIntervalSince1970: value.expiresAt))
    }
}
