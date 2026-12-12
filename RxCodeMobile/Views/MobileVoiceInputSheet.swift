import AVFoundation
import RxCodeChatKit
import SwiftUI

typealias MobileVoiceInputSession = ComposerVoiceSession
typealias MobileVoiceRecordingContent = VoiceRecordingContent
typealias MobileVoiceReviewContent = VoiceReviewContent
typealias MobileComposerButton = VoiceComposerButton

extension ComposerVoiceSession {
    convenience init() {
        self.init(speech: MobileSpeechRecognizer(audioSession: MobileAudioSession.shared),
                  canRecord: { MobileCallCoordinator.shared.current == nil },
                  buttonTap: MobileHaptics.buttonTap, didReview: MobileHaptics.connected)
    }
}

extension View {
    /// Language sheet, permission alerts, draft syncing and audio lifecycle for a voice composer.
    func mobileVoiceInput(session: MobileVoiceInputSession, text: Binding<String>) -> some View {
        modifier(MobileVoiceInputModifier(text: text, session: session))
    }
}

private struct MobileVoiceInputModifier: ViewModifier {
    @Binding var text: String
    var session: MobileVoiceInputSession

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage(VoiceLocale.storageKey) private var localeIdentifier = Locale.current.identifier

    func body(content: Content) -> some View {
        @Bindable var session = session
        content
            .sheet(isPresented: $session.showingSettings, onDismiss: {
                if session.mode == .recording { session.resume(locale: localeIdentifier) }
            }) {
                NavigationStack {
                    VoiceLanguageView(selection: $localeIdentifier, onSelection: MobileHaptics.buttonTap)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { MobileHaptics.buttonTap(); session.showingSettings = false }
                            }
                        }
                }
                .mobileSheetPresentation()
            }
            .alert("Voice Input Unavailable", isPresented: Binding(
                get: { session.speech.errorMessage != nil },
                set: { if !$0 { session.speech.errorMessage = nil } }
            )) {
                Button("Language Settings") { session.openSettings() }
                if session.speech.needsSettings {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                Button("OK", role: .cancel) { session.speech.errorMessage = nil }
            } message: {
                Text(session.speech.errorMessage ?? "")
            }
            .onChange(of: session.speech.transcript) { _, _ in
                if session.mode == .recording { text = session.draft }
            }
            .onChange(of: session.speech.phase) { _, phase in
                if phase == .idle { session.captureEnded() }
            }
            .onChange(of: session.speech.errorMessage) { _, message in
                if message != nil { MobileHaptics.connectionError() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { session.interrupt() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in session.interrupt() }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notification in
                if let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                   reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { session.interrupt() }
            }
            .onDisappear {
                guard session.mode == .recording else { return }
                text = session.draft
                _ = session.discard()
            }
    }
}

/// Glass circle that sits beside the composer capsule (cancel recording, stop streaming).
struct MobileComposerSideButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var tint: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint ?? .primary)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
                .glassEffect(.regular.tint(tint?.opacity(0.2)).interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct MobileVoiceMicButton: View {
    @Binding var text: String
    var session: MobileVoiceInputSession
    @AppStorage(VoiceLocale.storageKey) private var localeIdentifier = Locale.current.identifier

    var body: some View {
        MobileComposerButton("Voice Input", systemImage: "waveform") {
            session.begin(draft: text, locale: localeIdentifier)
        }
        .accessibilityIdentifier("voice-input-button")
        .disabled(MobileCallCoordinator.shared.current != nil)
        .contextMenu {
            Button("Recognition Language", systemImage: "globe") { session.openSettings() }
        }
    }
}

struct MobileVoiceCancelButton: View {
    var action: () -> Void

    var body: some View {
        MobileComposerSideButton(title: "Discard Voice Message", systemImage: "xmark") {
            MobileHaptics.buttonTap()
            action()
        }
            .accessibilityIdentifier("voice-input-cancel")
    }
}

/// Plain task input with inline recording and transcript review.
struct MobileTaskVoiceField: View {
    @Binding var text: String
    let placeholder: String
    @State private var session = MobileVoiceInputSession()
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if session.isPresented {
                MobileComposerButton("Discard Recording", systemImage: "xmark") {
                    MobileHaptics.buttonTap()
                    text = session.discard()
                }
            }
            switch session.mode {
            case .idle:
                TextField(placeholder, text: $text, axis: .vertical)
                    .lineLimit(1...8)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .frame(maxWidth: .infinity, alignment: .leading)
                MobileVoiceMicButton(text: $text, session: session)
            case .recording:
                MobileVoiceRecordingContent(session: session)
            case .review:
                MobileVoiceReviewContent(session: session, canSend: true, onSend: {
                    text = session.draft
                    session.endReview()
                }, onEdit: {
                    text = session.draft
                    session.endReview()
                    isFocused = true
                }, sendTitle: "Use Text")
            }
        }
        .frame(minHeight: 44)
        .animation(.snappy, value: session.mode)
        .mobileVoiceInput(session: session, text: $text)
        .onChange(of: session.mode) { _, mode in
            if mode == .recording { isFocused = false }
        }
    }
}
