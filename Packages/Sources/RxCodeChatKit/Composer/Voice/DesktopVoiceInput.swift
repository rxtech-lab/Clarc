#if os(macOS)
import AVFoundation
import SwiftUI

public extension ComposerVoiceSession {
    convenience init() {
        self.init(speech: ComposerSpeechRecognizer())
    }

    func reset() {
        _ = discard()
    }
}

public struct DesktopVoiceButton: View {
    private let session: ComposerVoiceSession
    private let draft: String
    @AppStorage(VoiceLocale.storageKey) private var locale = Locale.current.identifier

    public init(session: ComposerVoiceSession, draft: String) {
        self.session = session
        self.draft = draft
    }

    public var body: some View {
        VoiceComposerButton("Voice Input", systemImage: "waveform") {
            session.begin(draft: draft, locale: locale)
        }
        .accessibilityIdentifier("voice-input-button")
        .help("Voice Input · Right-click to choose a language")
        .contextMenu {
            Button("Recognition Language…", systemImage: "globe") { session.openSettings() }
        }
    }
}

public extension View {
    /// Keep recognition hypotheses out of the editor, paste handlers and outgoing messages until review.
    func desktopVoiceInput(session: ComposerVoiceSession, text: Binding<String>, canSend: Bool = true,
                           onSend: (() -> Void)? = nil, onEdit: @escaping () -> Void = {}) -> some View {
        modifier(DesktopVoiceInput(session: session, text: text, canSend: canSend, onSend: onSend, onEdit: onEdit))
    }
}

private struct DesktopVoiceInput: ViewModifier {
    @Bindable var session: ComposerVoiceSession
    @Binding var text: String
    let canSend: Bool
    let onSend: (() -> Void)?
    let onEdit: () -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var isEnabled
    @AppStorage(VoiceLocale.storageKey) private var locale = Locale.current.identifier

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if session.isPresented {
                HStack(alignment: .top, spacing: 12) {
                    Button("Discard Recording", systemImage: "xmark") { session.reset() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .frame(width: 32, height: 32)
                        .keyboardShortcut(.cancelAction)
                        .help("Discard Recording")
                        .accessibilityIdentifier("voice-input-cancel")
                    if session.mode == .recording {
                        VoiceRecordingContent(session: session)
                    } else {
                        VoiceReviewContent(session: session, canSend: canSend, onSend: {
                            accept()
                            onSend?()
                        }, onEdit: {
                            accept()
                            onEdit()
                        }, sendTitle: onSend == nil ? "Use Text" : "Send Voice Message")
                    }
                }
                .frame(maxWidth: .infinity)
            } else {
                content
            }
        }
        .sheet(isPresented: $session.showingSettings, onDismiss: {
            if session.mode == .recording { session.resume(locale: locale) }
        }) {
            NavigationStack {
                VStack(spacing: 0) {
                    VoiceLanguageView(selection: $locale)
                    Divider()
                    HStack {
                        Label(Locale.current.localizedString(forIdentifier: locale) ?? locale, systemImage: "globe")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("Done") { session.showingSettings = false }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                }
            }
            .frame(minWidth: 400, idealWidth: 460, minHeight: 450, idealHeight: 540)
        }
        .alert("Voice Input Unavailable", isPresented: Binding(
            get: { session.speech.errorMessage != nil },
            set: { if !$0 { session.speech.errorMessage = nil } }
        )) {
            if let permission = session.speech.deniedPermission {
                Button("Open System Settings") {
                    let pane = permission == .microphone ? "Privacy_Microphone" : "Privacy_SpeechRecognition"
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                        openURL(url)
                    }
                }
            }
            Button("Recognition Language…") { session.openSettings() }
            Button("OK", role: .cancel) {}
        } message: {
            Text(session.speech.errorMessage ?? "")
        }
        .onChange(of: session.speech.phase) { _, phase in
            if phase == .idle { session.captureEnded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange)
            .receive(on: RunLoop.main)) { note in
            if session.speech.ownsEngine(note.object) { session.interrupt() }
        }
        .onChange(of: isEnabled) { if !isEnabled { session.interrupt() } }
        .onChange(of: text) { if session.isPresented { session.reset() } }
        .onDisappear { session.reset() }
    }

    private func accept() {
        text = session.draft
        session.endReview()
    }
}
#endif
