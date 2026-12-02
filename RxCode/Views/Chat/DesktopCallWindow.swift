import RxAgentVoice
import RxCodeCore
import RxCodeSync
import SwiftUI

@MainActor
final class DesktopCallWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = DesktopCallWindowPresenter()
    private(set) var window: NSWindow?
    private var owner: DesktopCallWindow.Owner?

    /// Shows the window of the current thread call. Pet calls never open it:
    /// the desktop pet and its companion panel already show the call.
    func show(activate: Bool = true) {
        let thread = DesktopThreadCall.shared
        if let invite = MobileSyncService.shared.voiceCalls.active?.invitation {
            guard case .thread = invite.conversation else { return }
            show(.paired(invite.id), title: invite.title, activate: activate)
        } else if let id = thread.generation, let target = thread.target {
            show(.thread(id), title: target.title, activate: activate)
        }
    }

    func show(_ owner: DesktopCallWindow.Owner, title: String, activate: Bool = true) {
        if let window, self.owner == owner {
            if activate { window.makeKeyAndOrderFront(nil) }
            return
        }
        window?.delegate = nil
        window?.close()
        self.owner = owner
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 410, height: 310),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.minSize = NSSize(width: 360, height: 265)
        window.contentViewController = NSHostingController(rootView: DesktopCallWindow(owner: owner, title: title) { [weak window] in
            window?.close()
        }.appThemeForeground())
        window.delegate = self
        self.window = window
        window.center()
        if activate { window.makeKeyAndOrderFront(nil); NSApp.activate() }
        else { window.orderFront(nil) }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, window === closed else { return }
        window = nil
        let closingOwner = owner
        owner = nil
        closingOwner?.hangUp()
    }
}

struct DesktopCallWindow: View {
    enum Owner: Equatable {
        case thread(UUID), paired(UUID)

        func hangUp() {
            switch self {
            case .paired(let id): MobileSyncService.shared.voiceCalls.end(id)
            case .thread(let id):
                Task { let call = DesktopThreadCall.shared; if call.generation == id { await call.end() } }
            }
        }
    }
    let owner: Owner
    let title: String
    let dismiss: () -> Void
    private let thread = DesktopThreadCall.shared

    private var session: VoiceSession? { thread.session }
    private var hasCall: Bool {
        switch owner {
        case .thread(let id): thread.generation == id
        case .paired(let id): MobileSyncService.shared.voiceCalls.active?.invitation.id == id
        }
    }
    private var muted: Bool { session?.isMuted == true }
    private var failure: String? {
        switch owner {
        case .thread: return thread.failure
        case .paired(let id):
            guard let ended = MobileSyncService.shared.voiceCalls.lastEnded, ended.invitation.id == id else { return nil }
            switch ended.phase {
            case .ended(.failed): return String(localized: "The audio connection to the iPhone ended.")
            case .ended(.unpaired): return String(localized: "The iPhone was unpaired during the call.")
            case .ended(.expired): return String(localized: "The iPhone did not answer in time.")
            default: return nil
            }
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "phone.circle.fill")
                .font(.system(size: 60, weight: .light))
                .foregroundStyle(ClaudeTheme.accent)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("voice-call-target")
            if let target = thread.target, case let .thread(_, _, provider, _) = target.conversation {
                Text("\(target.projectName) · \(provider.displayNameText)").foregroundStyle(.secondary)
            }
            Text(status).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 18) {
                Button(muted ? "Unmute" : "Mute", systemImage: muted ? "mic.slash.fill" : "mic.fill") {
                    session?.setMuted(!muted)
                }
                .disabled(session?.lifecycle != .active)
                Button("Hang Up", systemImage: "phone.down.fill", role: .destructive, action: dismiss)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("voice-call-hang-up")
            }
            .controlSize(.large)
            .padding(.top, 12)
        }
        .padding(32)
        .frame(minWidth: 360, maxWidth: .infinity, minHeight: 265, maxHeight: .infinity)
        .onChange(of: hasCall) { _, active in
            if !active && failure == nil { dismiss() }
        }
        .alert("Call Ended", isPresented: Binding(get: { failure != nil }, set: { shown in
            if !shown {
                thread.clearFailure()
                dismiss()
            }
        })) { Button("OK") {} } message: { Text(failure ?? "") }
    }

    private var status: LocalizedStringKey {
        if failure != nil { return "Call ended" }
        if case .paired = owner, MobileSyncService.shared.voiceCalls.active?.phase == .ringing { return "Ringing iPhone…" }
        guard session?.lifecycle == .active else { return "Connecting…" }
        if muted { return "Muted" }
        switch session?.activity {
        case .agentSpeaking: return "Speaking"
        case .thinking, .usingTools: return "Thinking"
        default: return "Listening"
        }
    }

}
