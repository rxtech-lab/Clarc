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

    private var isPresented: Binding<Bool> {
        Binding(get: { isVisible && calls.showing }, set: {
            if isVisible { calls.showing = $0 }
        })
    }

    func body(content: Content) -> some View {
        presented(content)
            .alert("Voice Call", isPresented: Binding(get: { isVisible && !calls.showing && calls.failure != nil }, set: {
                if isVisible && !$0 { calls.failure = nil }
            })) { Button("OK") {} } message: { Text(calls.failure ?? "") }
    }

    /// iPhone shows the call full screen, like the system call screen. iPad
    /// keeps it in a sheet over the split view.
    @ViewBuilder
    private func presented(_ content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.fullScreenCover(isPresented: isPresented) { MobileVoiceCallView(calls: calls) }
        } else {
            content.sheet(isPresented: isPresented) {
                MobileVoiceCallView(calls: calls).mobileSheetPresentation([.large])
            }
        }
    }
}

struct MobileVoiceCallButton: View {
    var target: VoiceCallTarget?
    var desktop: PairedDesktop?
    var onPair: (() -> Void)?
    private let calls = MobileCallCoordinator.shared
    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            if calls.current != nil { calls.showing = true }
            else if let desktop, let target, desktop.voiceCalls?.supports(.phone) == true {
                calls.dial(target, desktop: desktop)
            } else if desktop == nil, let onPair {
                onPair()
            } else {
                calls.failure = String(localized: "Voice calling is unavailable on this Mac.")
            }
        } label: {
            Label(calls.current == nil ? "Call" : "Current Call", systemImage: calls.current == nil ? "phone" : "phone.fill")
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityIdentifier("mobile-voice-call")
    }

    private var accessibilityTitle: Text {
        if calls.current != nil { return Text("Show call with \(calls.title)") }
        if let target { return Text("Call \(target.title)") }
        return desktop == nil ? Text("Pair a Mac to call") : Text("Call")
    }
}

/// Full-screen call screen modeled on the iPhone's in-call layout: caller and
/// status at the top, round controls at the bottom, and a minimize button that
/// returns to the app while the call keeps running.
struct MobileVoiceCallView: View {
    let calls: MobileCallCoordinator
    @EnvironmentObject private var state: MobileAppState
    @State private var onSpeaker = false

    private var statusText: LocalizedStringKey? {
        if !calls.hasConnected { return "Connecting…" }
        if !calls.connected || calls.current?.hostConfirmed != true { return "Reconnecting…" }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Minimize", systemImage: "chevron.down") {
                    MobileHaptics.buttonTap()
                    calls.showing = false
                }
                .labelStyle(.iconOnly)
                .font(.title3.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .accessibilityLabel("Minimize call")
                .accessibilityIdentifier("mobile-call-minimize")
                Spacer()
            }
            .padding(.horizontal)

            VStack(spacing: 10) {
                Group {
                    if let call = calls.current, call.host == state.pairedDesktopPubkey,
                       let invite = call.invitation, let agent = state.agentHub.agent(for: invite) {
                        MobileAgentAvatar(profile: agent.profile, picture: MobileAgentPictures.image(agent, host: call.host), size: 104)
                    } else {
                        Image(systemName: "sparkles")
                    }
                }
                    .font(.system(size: 44, weight: .medium))
                    .frame(width: 104, height: 104)
                    .background(.white.opacity(0.18), in: .circle)
                    .accessibilityHidden(true)
                    .padding(.bottom, 8)
                Text(calls.title)
                    .font(.largeTitle)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .accessibilityIdentifier("mobile-voice-call-target")
                status
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.7))
                    .accessibilityIdentifier("mobile-voice-call-status")
            }
            .padding(.horizontal, 24)
            .padding(.top, 32)

            Spacer(minLength: 24)

            HStack(spacing: 40) {
                Button {
                    MobileHaptics.buttonTap()
                    calls.requestMute()
                } label: {
                    CallControl(title: "Mute", systemImage: calls.muted ? "mic.slash.fill" : "mic.slash", isOn: calls.muted)
                }
                .disabled(!calls.hasConnected)
                .opacity(calls.hasConnected ? 1 : 0.45)
                .accessibilityLabel(calls.muted ? "Unmute" : "Mute")
                .accessibilityIdentifier("mobile-call-mute")

                Menu {
                    Button("Speaker", systemImage: "speaker.wave.3.fill") { selectRoute(speaker: true) }
                    ForEach(AVAudioSession.sharedInstance().availableInputs ?? [], id: \.uid) { input in
                        Button(input.portName) { selectRoute(input: input) }
                    }
                } label: {
                    CallControl(title: "Audio", systemImage: onSpeaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill", isOn: onSpeaker)
                }
                .accessibilityLabel("Audio route")
                .accessibilityIdentifier("mobile-call-audio-route")
            }
            .buttonStyle(.plain)

            Button {
                MobileHaptics.buttonTap()
                calls.requestEnd()
            } label: {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 76, height: 76)
                    .background(.red, in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hang Up")
            .accessibilityIdentifier("mobile-call-hang-up")
            .padding(.top, 36)
            .padding(.bottom, 48)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(
                colors: [Color(white: 0.22), Color(white: 0.06)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .onAppear(perform: refreshSpeakerState)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            refreshSpeakerState()
        }
        .alert("Voice Call", isPresented: Binding(get: { calls.showing && calls.failure != nil }, set: {
            if !$0 { calls.failure = nil }
        })) { Button("OK") {} } message: { Text(calls.failure ?? "") }
    }

    /// Before the call connects this is the connection state. Once connected
    /// it's a running timer, like the system call screen.
    @ViewBuilder
    private var status: some View {
        if let statusText {
            Text(statusText)
        } else if let connectedAt = calls.connectedAt {
            TimelineView(.periodic(from: connectedAt, by: 1)) { context in
                Text(Self.duration(from: connectedAt, to: context.date))
                    .monospacedDigit()
            }
        } else {
            Text("Connected")
        }
    }

    private static func duration(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let (h, m, s) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private func refreshSpeakerState() {
        onSpeaker = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    private func selectRoute(input: AVAudioSessionPortDescription? = nil, speaker: Bool = false) {
        MobileHaptics.buttonTap()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setPreferredInput(input)
            try session.overrideOutputAudioPort(speaker ? .speaker : .none)
        } catch { calls.failure = error.localizedDescription }
        refreshSpeakerState()
    }
}

/// Round in-call control with a caption, as on the iPhone call screen. The
/// circle fills white when the control is on.
private struct CallControl: View {
    let title: LocalizedStringKey
    let systemImage: String
    let isOn: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(isOn ? Color.black : Color.white)
                .frame(width: 72, height: 72)
                .background(isOn ? Color.white : Color.white.opacity(0.18), in: .circle)
            Text(title)
                .font(.footnote)
        }
        .contentShape(.rect)
    }
}

#Preview("Call screen") {
    MobileVoiceCallView(calls: .shared).environmentObject(MobileAppState())
}
