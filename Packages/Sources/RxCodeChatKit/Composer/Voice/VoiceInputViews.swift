import Speech
import SwiftUI

public enum VoiceLocale {
    #if os(macOS)
    public static let storageKey = "desktop.voiceInput.locale"
    #else
    public static let storageKey = "mobile.voiceInput.locale"
    #endif

    static func normalized(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-")
    }

    static func shortName(_ identifier: String) -> String {
        Locale(identifier: identifier).language.languageCode?.identifier.uppercased() ?? identifier
    }
}

/// Mic, Send and Stop share one footprint at the trailing edge of the composer capsule.
public struct VoiceComposerButton: View {
    public enum Style { case accent, plain, destructive }

    #if os(macOS)
    static let size: CGFloat = 32
    #else
    static let size: CGFloat = 36
    #endif

    let title: LocalizedStringKey
    let systemImage: String
    var style: Style = .plain
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    public init(_ title: LocalizedStringKey, systemImage: String, style: Style = .plain, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.style = style
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: style == .plain ? 20 : 16, weight: .bold))
                .foregroundStyle(style == .plain ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
                .frame(width: Self.size, height: Self.size)
                .background(fill, in: Circle())
                .contentShape(Circle())
                .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private var fill: AnyShapeStyle {
        switch style {
        case .accent: AnyShapeStyle(Color.accentColor)
        case .plain: AnyShapeStyle(Color.clear)
        case .destructive: AnyShapeStyle(Color.red)
        }
    }
}

/// Live recording content that takes the text field's place inside the composer capsule.
public struct VoiceRecordingContent: View {
    var session: ComposerVoiceSession
    @AppStorage(VoiceLocale.storageKey) private var localeIdentifier = Locale.current.identifier

    public init(session: ComposerVoiceSession) { self.session = session }

    private var isRecording: Bool { session.speech.phase == .recording }
    private var isPreparing: Bool {
        session.speech.phase != .recording
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(.red)
                .symbolEffect(.pulse, options: .repeating, isActive: isRecording)
                .accessibilityHidden(true)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = max(0, Int(context.date.timeIntervalSince(session.startedAt)))
                Text(VoiceDuration.format(TimeInterval(seconds)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .accessibilityLabel("Recording duration")
            }
            VoiceWaveform(levels: session.speech.levels, isRecording: isRecording)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
            Button {
                session.openSettings()
            } label: {
                Text(VoiceLocale.shortName(localeIdentifier))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPreparing)
            .help("Recognition Language")
            .accessibilityLabel("Recognition Language")
            .accessibilityValue(Locale.current.localizedString(forIdentifier: localeIdentifier) ?? localeIdentifier)
            .accessibilityIdentifier("voice-input-settings")
            ZStack {
                if isPreparing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(session.speech.phase == .authorizing ? "Requesting permission…" : "Finishing…")
                        .transition(.scale.combined(with: .opacity))
                } else {
                    VoiceComposerButton("Stop Recording", systemImage: "stop.fill", style: .destructive) {
                        session.stop()
                    }
                    .accessibilityIdentifier("voice-input-stop")
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .frame(width: VoiceComposerButton.size, height: VoiceComposerButton.size)
            .animation(.snappy, value: isPreparing)
        }
        .frame(minHeight: VoiceComposerButton.size)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-input-recording-bar")
    }
}

/// After Stop: the recorded waveform with Send, and the transcription beneath it.
public struct VoiceReviewContent: View {
    var session: ComposerVoiceSession
    var canSend: Bool
    var onSend: () -> Void
    var onEdit: () -> Void
    var sendTitle: LocalizedStringKey

    public init(session: ComposerVoiceSession, canSend: Bool, onSend: @escaping () -> Void,
                onEdit: @escaping () -> Void, sendTitle: LocalizedStringKey = "Send Voice Message") {
        self.session = session
        self.canSend = canSend
        self.onSend = onSend
        self.onEdit = onEdit
        self.sendTitle = sendTitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                RecordedWaveform(levels: session.recordedLevels)
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                Text(VoiceDuration.format(session.duration))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                VoiceComposerButton(sendTitle, systemImage: "arrow.up", style: .accent) {
                    session.buttonTap()
                    onSend()
                }
                .disabled(!canSend || !session.hasDraft)
                .accessibilityIdentifier("voice-input-send")
            }
            Button {
                session.buttonTap()
                onEdit()
            } label: {
                Text(session.hasDraft ? session.draft : String(localized: "No speech detected"))
                    .font(.body)
                    .foregroundStyle(session.hasDraft ? .primary : .secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 8)
                    .padding(.bottom, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edit the transcribed text")
            .accessibilityIdentifier("voice-input-transcript")
            .transition(.move(edge: .top).combined(with: .opacity))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-input-review")
    }
}

enum VoiceDuration {
    static func format(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

public struct VoiceLanguageView: View {
    @Binding var selection: String
    var onSelection: () -> Void
    public init(selection: Binding<String>, onSelection: @escaping () -> Void = {}) {
        _selection = selection
        self.onSelection = onSelection
    }

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    // Show Apple's full locale list; availability is validated again before capture.
    private let locales = SFSpeechRecognizer.supportedLocales().sorted {
        (Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier)
            .localizedStandardCompare(Locale.current.localizedString(forIdentifier: $1.identifier) ?? $1.identifier) == .orderedAscending
    }

    private var filteredLocales: [Locale] {
        locales.filter {
            search.isEmpty || VoiceLocale.normalized($0.identifier).localizedStandardContains(VoiceLocale.normalized(search))
                || (Locale.current.localizedString(forIdentifier: $0.identifier) ?? "").localizedStandardContains(search)
        }
    }

    public var body: some View {
        List {
            Section {
                ForEach(filteredLocales, id: \.identifier) { locale in
                    Button {
                        selection = locale.identifier
                        onSelection()
                        dismiss()
                    } label: {
                        HStack {
                            Text(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                                .foregroundStyle(.primary)
                            Spacer()
                            if VoiceLocale.normalized(locale.identifier) == VoiceLocale.normalized(selection) {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("voice-input-locale-\(VoiceLocale.normalized(locale.identifier))")
                }
            } footer: {
                Text("On-device language availability depends on your device and installed dictation languages. Audio is never sent to a speech recognition server.")
            }
        }
        .overlay {
            if filteredLocales.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .searchable(text: $search)
        .navigationTitle("Recognition Language")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #else
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }
}

private struct VoiceWaveform: View {
    var levels: [Float]
    var isRecording: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 2) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule()
                        .fill(isRecording ? Color.red.opacity(0.65) : Color.secondary.opacity(0.3))
                        .frame(height: max(4, CGFloat(levels[index]) * geometry.size.height))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: geometry.size.height)
            .animation(reduceMotion ? nil : .linear(duration: 0.08), value: levels)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isRecording ? "Microphone sound level" : "Microphone stopped")
        .accessibilityIdentifier("voice-input-waveform")
    }
}

/// Static waveform of a finished recording; bars grow in when review appears.
private struct RecordedWaveform: View {
    var levels: [Float]
    @State private var revealed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 2) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule()
                        .fill(Color.accentColor.opacity(0.8))
                        .frame(height: max(3, CGFloat(revealed ? levels[index] : 0.05) * geometry.size.height))
                        .frame(maxWidth: .infinity)
                        .animation(
                            reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.3).delay(Double(index) * 0.012),
                            value: revealed
                        )
                }
            }
            .frame(height: geometry.size.height)
        }
        .onAppear { revealed = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recorded audio waveform")
        .accessibilityIdentifier("voice-input-recorded-waveform")
    }
}
