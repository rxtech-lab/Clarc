import AVKit
import RxCodeSync
import SwiftUI

extension View {
    /// The paired workspace can itself be a full-screen cover. Present from the
    /// visible workspace so the call controls are reachable from either toolbar.
    func mobileVoiceCallPresentation(isVisible: Bool = true) -> some View {
        modifier(MobileCallPresentation(isVisible: isVisible))
    }
}

private struct MobileCallPresentation: ViewModifier {
    let isVisible: Bool
    private let calls = MobileCallCoordinator.shared

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { isVisible && calls.showing }, set: {
                if isVisible { calls.showing = $0 }
            })) {
                MobileVoiceCallView(calls: calls).mobileSheetPresentation([.medium, .large])
            }
            .alert("Voice Call", isPresented: Binding(get: { isVisible && !calls.showing && calls.failure != nil }, set: {
                if isVisible && !$0 { calls.failure = nil }
            })) { Button("OK") {} } message: { Text(calls.failure ?? "") }
    }
}

struct MobileVoiceCallButton: View {
    let target: VoiceCallTarget
    let desktop: PairedDesktop
    private let calls = MobileCallCoordinator.shared
    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            if calls.current != nil { calls.showing = true }
            else { calls.dial(target, desktop: desktop) }
        } label: {
            Label(calls.current == nil ? "Call" : "Current Call", systemImage: calls.current == nil ? "phone" : "phone.fill")
        }
        .accessibilityLabel(calls.current == nil ? "Call \(target.title)" : "Show call with \(calls.title)")
        .accessibilityIdentifier("mobile-voice-call")
    }
}

struct MobileVoiceCallView: View {
    let calls: MobileCallCoordinator
    private var status: LocalizedStringKey {
        if !calls.hasConnected { return "Connecting…" }
        if !calls.connected || calls.current?.hostConfirmed != true { return "Reconnecting…" }
        return calls.muted ? "Muted" : "Connected"
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "phone.circle.fill").font(.system(size: 66)).foregroundStyle(.tint).accessibilityHidden(true)
                Text(calls.title).font(.title2.bold()).multilineTextAlignment(.center)
                    .accessibilityIdentifier("mobile-voice-call-target")
                Text(status)
                    .foregroundStyle(.secondary)
                HStack(spacing: 24) {
                    Button(calls.muted ? "Unmute" : "Mute", systemImage: calls.muted ? "mic.slash.fill" : "mic.fill") {
                        MobileHaptics.buttonTap()
                        calls.requestMute()
                    }
                    .disabled(!calls.hasConnected)
                    Menu("Audio route", systemImage: "speaker.wave.2.fill") {
                        Button("Speaker", systemImage: "speaker.wave.3.fill") { selectRoute(speaker: true) }
                        ForEach(AVAudioSession.sharedInstance().availableInputs ?? [], id: \.uid) { input in
                            Button(input.portName) { selectRoute(input: input) }
                        }
                    }
                    Button("Hang Up", systemImage: "phone.down.fill", role: .destructive) {
                        MobileHaptics.buttonTap()
                        calls.requestEnd()
                    }
                    .accessibilityIdentifier("mobile-call-hang-up")
                }
                .labelStyle(.iconOnly)
                .controlSize(.large)
                .buttonStyle(.bordered)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Voice Call")
            .navigationBarTitleDisplayMode(.inline)
            .alert("Voice Call", isPresented: Binding(get: { calls.showing && calls.failure != nil }, set: {
                if !$0 { calls.failure = nil }
            })) { Button("OK") {} } message: { Text(calls.failure ?? "") }
        }
    }
    private func selectRoute(input: AVAudioSessionPortDescription? = nil, speaker: Bool = false) {
        MobileHaptics.buttonTap()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setPreferredInput(input)
            try session.overrideOutputAudioPort(speaker ? .speaker : .none)
        } catch { calls.failure = error.localizedDescription }
    }
}
