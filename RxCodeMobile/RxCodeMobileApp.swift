import SwiftUI
import RxCodeCore
import RxCodeSync
import TipKit

@main
struct RxCodeMobileApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var state: MobileAppState { appDelegate.pairedState }
    @State private var cloud = MobileCloudState()
    @State private var windowState = WindowState()
    @State private var liveActivityCoordinator = MobileLiveActivityCoordinator()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        try? Tips.configure([
            .displayFrequency(.immediate),
            .datastoreLocation(.applicationDefault),
        ])
        // Suppress TipKit popovers during UI tests — they overlay the UI and
        // intercept taps. No-op outside a UI-test launch.
        if UITestSupport.isActive {
            Tips.hideAllTipsForTesting()
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .environment(cloud)
                .task { await cloud.restore(); state.voicePush.refresh(state) }
                .onChange(of: cloud.accountID) { _, _ in state.voicePush.refresh(state) }
                .environment(windowState)
                .onAppear {
                    state.taskCloud = cloud
                    appDelegate.mobileState = state
                    MobileCallCoordinator.shared.bind(state)
                    appDelegate.cloudState = cloud
                    liveActivityCoordinator.bind(state: state)
                    state.start()
                }
                .onOpenURL { url in
                    handlePairingURL(url)
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL else { return }
                    handlePairingURL(url)
                }
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            NSLog("[Lifecycle] scenePhase \(String(describing: oldPhase)) -> \(String(describing: newPhase))")
            state.handleScenePhase(newPhase)
            if newPhase == .active {
                Task { if cloud.isSignedIn { await cloud.push.synchronize(accountID: cloud.accountID) } }
            }
        }
    }

    private func handlePairingURL(_ url: URL) {
        guard Self.isPairingURL(url) else { return }
        MobileHaptics.buttonTap()
        Task {
            await state.pair(from: url, displayName: UIDevice.current.name)
        }
    }

    private static func isPairingURL(_ url: URL) -> Bool {
        if url.absoluteString.hasPrefix(PairingToken.legacySchemePrefix) {
            return true
        }
        guard url.scheme == "https",
              url.host?.lowercased() == PairingToken.deeplinkHost,
              url.path == PairingToken.deeplinkPath,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems?.contains(where: { $0.name == "token" && !($0.value ?? "").isEmpty }) == true else {
            return false
        }
        return true
    }
}
