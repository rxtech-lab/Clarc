import Foundation
import RxCodeSync

@MainActor
final class MobileVoicePushRegistration {
    private var token: Data?
    private var registered: [UUID: Data] = [:]
    private var advertisedTokens: [UUID: Data] = [:]
    private var worker: Task<Void, Never>?
    private var revision = 0
    private let removalKey = "mobileSync.pendingVoicePushRemovals"

    func capabilities(for desktop: PairedDesktop?) -> VoiceCallCapabilities {
        let id = desktop?.voipRegistrationID
        var offer: VoiceCallCapabilities.PushToken?
        if let id, let token, desktop?.voiceCalls?.canRegisterPhone == true, registered[id] != token {
            offer = .init(token: token, environment: MobileAppState.currentAPNsEnvironment)
        }
        let ready = id != nil && (desktop?.voipRegistered == true || offer != nil)
        return .init(outgoing: true, incoming: ready, incomingRegistrationID: ready ? id : nil, pushToken: offer)
    }

    func updated(_ value: Data, app: MobileAppState) {
        token = value
        refresh(app)
    }

    func invalidated(app: MobileAppState) {
        token = nil
        for index in app.pairedDesktops.indices {
            enqueueRemoval(app.pairedDesktops[index])
            app.pairedDesktops[index].voipRegistrationID = nil
            app.pairedDesktops[index].voipRegistered = nil
        }
        registered.removeAll()
        app.savePairedDesktops()
        refresh(app)
        Task { await app.requestSnapshot(reason: "voip_token_invalidated") }
    }

    func remove(_ desktop: PairedDesktop, app: MobileAppState) {
        enqueueRemoval(desktop)
        refresh(app)
    }

    private func enqueueRemoval(_ desktop: PairedDesktop) {
        guard let id = desktop.voipRegistrationID else { return }
        registered[id] = nil
        advertisedTokens[id] = nil
        var pending = UserDefaults.standard.dictionary(forKey: removalKey) as? [String: String] ?? [:]
        pending[id.uuidString] = desktop.pubkeyHex
        UserDefaults.standard.set(pending, forKey: removalKey)
    }

    func refresh(_ app: MobileAppState) {
        revision += 1
        guard worker == nil else { return }
        worker = Task { @MainActor in
            defer { worker = nil }
            var processed: Int
            repeat {
                processed = revision
                await synchronize(app)
            } while processed != revision
        }
    }

    private func synchronize(_ app: MobileAppState) async {
        let pending = UserDefaults.standard.dictionary(forKey: removalKey) as? [String: String] ?? [:]
        for (key, host) in pending {
            guard let id = UUID(uuidString: key),
                  let pair = try? VoiceCallPushPair(id: id, identity: app.identity, peer: host, isHost: false) else { continue }
            do {
                try await pair.revoke()
                var latest = UserDefaults.standard.dictionary(forKey: removalKey) as? [String: String] ?? [:]
                latest.removeValue(forKey: key)
                UserDefaults.standard.set(latest, forKey: removalKey)
            } catch { continue }
        }
        guard let token, !app.pairedDesktops.isEmpty else { return }
        let account = await RxAuthService.shared.accessToken()
        for desktop in app.pairedDesktops {
            guard let index = app.pairedDesktops.firstIndex(where: { $0.id == desktop.id && $0.pairedAt == desktop.pairedAt }),
                  self.token == token else { continue }
            let id = app.pairedDesktops[index].voipRegistrationID ?? UUID()
            if app.pairedDesktops[index].voipRegistrationID == nil {
                app.pairedDesktops[index].voipRegistrationID = id
                app.savePairedDesktops()
            }
            guard registered[id] != token else { continue }
            if let offer = capabilities(for: app.pairedDesktops[index]).pushToken, advertisedTokens[id] != offer.token {
                await advertise(app.pairedDesktops[index], app: app)
                advertisedTokens[id] = offer.token
            }
            guard self.token == token, app.pairedDesktops.contains(where: { $0.voipRegistrationID == id }),
                  account != nil || desktop.voipRegistered == true else { continue }
            do {
                let pair = try VoiceCallPushPair(id: id, identity: app.identity, peer: desktop.pubkeyHex, isHost: false)
                do {
                    try await pair.register(token: token, environment: MobileAppState.currentAPNsEnvironment)
                } catch {
                    guard let account else { continue }
                    try await pair.register(token: token, environment: MobileAppState.currentAPNsEnvironment, accountToken: account)
                }
                guard self.token == token, let saved = app.pairedDesktops.firstIndex(where: { $0.voipRegistrationID == id }) else { continue }
                registered[id] = token
                app.pairedDesktops[saved].voipRegistered = true
                app.savePairedDesktops()
                await advertise(app.pairedDesktops[saved], app: app)
            } catch { continue }
        }
    }

    private func advertise(_ desktop: PairedDesktop, app: MobileAppState) async {
        if desktop.id == app.activePairedDesktop?.id {
            await app.requestSnapshot(reason: "voip_pair_registration")
        } else if PairedDesktop.normalizeRelay(desktop.relayURL) == PairedDesktop.normalizeRelay(app.relayURL.absoluteString) {
            let payload = RequestSnapshotPayload(voiceCalls: capabilities(for: desktop))
            try? await app.client.send(.requestSnapshot(payload), toHex: desktop.pubkeyHex)
        }
    }
}
