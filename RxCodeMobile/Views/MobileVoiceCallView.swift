import RxAgentManagement
import AVKit
import RxCodeCore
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
    /// UIKit drops an alert presented while the call screen is still closing, so a failure waits for its dismissal.
    @State private var callScreenIsUp = false

    private var isPresented: Binding<Bool> {
        Binding(get: { isVisible && calls.showing }, set: {
            if isVisible { calls.showing = $0 }
        })
    }

    func body(content: Content) -> some View {
        presented(content)
            .alert("Voice Call", isPresented: Binding(get: { isVisible && !calls.showing && !callScreenIsUp && calls.failure != nil }, set: {
                if isVisible && !$0 { calls.failure = nil }
            })) { Button("OK") {} } message: { Text(calls.failure ?? "") }
    }

    /// iPhone shows the call full screen, like the system call screen. iPad
    /// keeps it in a sheet over the split view.
    @ViewBuilder
    private func presented(_ content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.fullScreenCover(isPresented: isPresented, onDismiss: { callScreenIsUp = false }) {
                MobileVoiceCallView(calls: calls).onAppear { callScreenIsUp = true }
            }
        } else {
            content.sheet(isPresented: isPresented, onDismiss: { callScreenIsUp = false }) {
                MobileVoiceCallView(calls: calls).mobileSheetPresentation([.large])
                    .onAppear { callScreenIsUp = true }
            }
        }
    }
}

struct MobileVoiceCallButton: View {
    let target: VoiceCallTarget
    let name: String
    let desktop: PairedDesktop
    var agent: AgentHubAgent?
    @EnvironmentObject private var state: MobileAppState
    private let calls = MobileCallCoordinator.shared
    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            let dial: AgentOperations.Handler = {
                if calls.current != nil { calls.showing = true }
                else { calls.dial(target, name: name, desktop: desktop) }
            }
            if let agent {
                var ops = AgentOperations()
                ops.register(.voiceChat, perform: dial)
                agent.managedAgent(state: state, operations: ops).startVoiceChat()
            } else { dial() }
        } label: {
            Label(calls.current == nil ? "Call" : "Current Call", systemImage: calls.current == nil ? "phone" : "phone.fill")
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityIdentifier("mobile-voice-call")
    }

    private var accessibilityTitle: Text {
        if calls.current != nil { return Text("Show call with \(calls.title)") }
        return Text("Call \(name)")
    }
}

/// Full-screen call screen modeled on the iPhone's in-call layout: caller and
/// status at the top, round controls at the bottom, and a minimize button that
/// returns to the app while the call keeps running.
struct MobileVoiceCallView: View {
    let calls: MobileCallCoordinator
    @EnvironmentObject private var state: MobileAppState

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
                avatar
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
                    Button("Speaker", systemImage: "speaker.wave.3.fill") { selectRoute(.speaker) }
                    ForEach(AVAudioSession.sharedInstance().availableInputs ?? [], id: \.uid) { input in
                        Button(input.portName) { selectRoute(.input(input.uid)) }
                    }
                } label: {
                    CallControl(title: "Audio", systemImage: calls.onSpeaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill", isOn: calls.onSpeaker)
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
        .alert("Voice Call", isPresented: Binding(get: { calls.showing && calls.failure != nil }, set: {
            if !$0 { calls.failure = nil }
        })) { Button("OK") {} } message: { Text(calls.failure ?? "") }
    }

    @ViewBuilder
    private var avatar: some View {
        if let call = calls.current, let invite = call.invitation {
            let agent = call.host == state.pairedDesktopPubkey ? state.agentHub.agent(for: invite) : nil
            if let avatar = invite.avatar, let id = invite.agentProfileID {
                let picture = MobileAgentPictures.image(avatar.png ?? agent?.avatarPNG, agentID: id, host: call.host)
                MobileAgentAvatar(symbol: avatar.symbol, colorHex: avatar.colorHex, picture: picture,
                                  lookID: agent?.profile.petLookId,
                                  sprite: MobileAgentPictures.image(agent?.petSpritePNG, agentID: id, host: call.host),
                                  activity: agent.map { state.petActivity(for: $0) } ?? .init(), size: 104)
            } else if let agent {
                MobileAgentAvatar(profile: agent.profile, agent: agent, state: state, size: 104)
            } else {
                Image(systemName: "sparkles")
            }
        } else {
            Image(systemName: "sparkles")
        }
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

    private func selectRoute(_ route: MobileCallAudioRoute) {
        MobileHaptics.buttonTap()
        calls.selectRoute(route)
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
