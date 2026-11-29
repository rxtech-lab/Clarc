import RxAgentVoice
import RxCodeCore
import RxCodeSync
import SwiftUI

@MainActor
final class DesktopCallWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = DesktopCallWindowPresenter()
    private(set) var window: NSWindow?
    private var owner: DesktopCallWindow.Owner?

    func show(activate: Bool = true) {
        let thread = DesktopThreadCall.shared
        let pet = PetController.shared
        if let invite = MobileSyncService.shared.voiceCalls.active?.invitation {
            show(.paired(invite.id), title: invite.title, activate: activate)
        } else if let id = thread.generation, let target = thread.target {
            show(.thread(id), title: target.title, activate: activate)
        } else if pet.hasVoiceSession, let title = pet.voiceConversationTitle {
            show(.pet(pet.voiceStartGeneration), title: title, activate: activate)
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
        case pet(UUID), thread(UUID), paired(UUID)

        func hangUp() {
            switch self {
            case .paired(let id): MobileSyncService.shared.voiceCalls.end(id)
            case .thread(let id):
                Task { let call = DesktopThreadCall.shared; if call.generation == id { await call.end() } }
            case .pet(let id):
                Task { let pet = PetController.shared; if pet.voiceStartGeneration == id { await pet.stopVoice() } }
            }
        }
    }
    let owner: Owner
    let title: String
    let dismiss: () -> Void
    private let thread = DesktopThreadCall.shared
    private let pet = PetController.shared

    private var session: VoiceSession? { thread.session ?? pet.voiceSession }
    private var hasCall: Bool {
        switch owner {
        case .pet(let id): pet.hasVoiceSession && pet.voiceStartGeneration == id
        case .thread(let id): thread.generation == id
        case .paired(let id): MobileSyncService.shared.voiceCalls.active?.invitation.id == id
        }
    }
    private var isPet: Bool {
        switch owner {
        case .pet: true
        case .thread: false
        case .paired:
            if case .pet = MobileSyncService.shared.voiceCalls.active?.invitation.conversation { true } else { false }
        }
    }
    private var muted: Bool { thread.target == nil ? pet.isMuted : session?.isMuted == true }
    private var failure: String? {
        switch owner {
        case .thread: return thread.failure
        case .pet: return pet.voiceCallFailure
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
            Image(systemName: isPet ? "pawprint.circle.fill" : "phone.circle.fill")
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
                    if thread.target != nil { session?.setMuted(!muted) } else { pet.toggleMute() }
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
                pet.voiceCallFailure = nil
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
