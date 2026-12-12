import Foundation

#if DEBUG
/// Parses UI-test launch arguments to configure mock relay connections,
/// skip pairing, and optionally reset persisted test preferences.
///
/// Entirely inert unless the app is launched in a UI-test mode, and compiled
/// only into Debug builds, so it never affects shipping behaviour.
enum UITestSupport {
    /// `true` when the app was launched by the UI test harness.
    static var isActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-uitest-mock") || ProcessInfo.processInfo.arguments.contains("-uitest-cloud")
    }

    /// Value following a `-flag value` pair in the launch arguments.
    static func value(for flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else {
            return nil
        }
        return args[index + 1]
    }

    /// WebSocket URL of the in-process mock relay server.
    static var relayURL: String? { value(for: "-uitest-relay-url") }

    /// A loopback object endpoint used by the synthetic Agent photo UI test.
    static var agentPhotoFixtureURL: URL? {
        guard isActive, let value = value(for: "-uitest-agent-photo-url"),
              let components = URLComponents(string: value), components.scheme == "http",
              components.host == "127.0.0.1" else { return nil }
        return components.url
    }

    /// Public-key hex of the deterministic desktop identity the mock impersonates.
    static var desktopPubkeyHex: String? { value(for: "-uitest-desktop-pubkey") }

    /// Rewrites `UserDefaults` before `MobileAppState` reads them, so the relay
    /// URL points at the mock and no pairing persisted by a previous run
    /// survives. Must run as the first statement of `MobileAppState.init()`.
    static func applyDefaultsOverrides() {
        guard isActive else { return }
        if let photoIDs = value(for: "-uitest-cached-photo"), let peer = desktopPubkeyHex,
           let encoded = ProcessInfo.processInfo.environment["UITEST_PHOTO_PNG"], let png = Data(base64Encoded: encoded) {
            for id in photoIDs.split(separator: ",").compactMap({ UUID(uuidString: String($0)) }) {
                let file = MobileChatImage.uploadedFile(peer: peer, id: id, index: 0)
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? png.write(to: file, options: .atomic)
            }
        }
        let defaults = UserDefaults.standard
        if !ProcessInfo.processInfo.arguments.contains("-uitest-restore-agent-chat"),
           defaults.string(forKey: MobileAssistantView.selectionKey)?.hasPrefix("{") == true {
            defaults.removeObject(forKey: MobileAssistantView.selectionKey)
        }
        if ProcessInfo.processInfo.arguments.contains("-uitest-reset-column-order") {
            defaults.removeObject(forKey: "mobile.tasks.columnOrder")
        }
        if let relayURL {
            defaults.set(relayURL, forKey: "mobileSync.relayURL")
        }
        // Drop any persisted pairing so `loadPairedDesktops()` starts clean and
        // the synthetic pairing injected afterwards is the only one.
        defaults.removeObject(forKey: MobileAppState.mobilePubkeyKey)
        defaults.removeObject(forKey: MobileAppState.pairedDesktopsKey)
        defaults.removeObject(forKey: MobileAppState.activeDesktopPubkeyKey)
        defaults.removeObject(forKey: MobileAppState.legacyDesktopPubkeyKey)
        defaults.removeObject(forKey: MobileAppState.legacyDesktopNameKey)
    }
}
#else
/// Release-build shim: the UI-test seam does not exist outside Debug builds.
enum UITestSupport {
    static var isActive: Bool { false }
    static func applyDefaultsOverrides() {}
}
#endif
