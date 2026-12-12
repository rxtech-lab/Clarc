import AVFoundation
import Observation
import Speech

/// iOS serializes dictation with call and pairing changes to its process-wide audio session.
@MainActor
public protocol DictationAudioSession: AnyObject {
    func activateDictation(for id: UUID) -> Task<Void, Error>
    func release(_ id: UUID)
}

/// Captures speech locally. Unsupported languages never fall back to server recognition.
@MainActor @Observable
public final class ComposerSpeechRecognizer {
    public enum Phase { case idle, authorizing, recording, finishing }

    public var transcript = ""
    public private(set) var phase: Phase = .idle
    public private(set) var levels = Array(repeating: Float(0), count: 40)
    /// Every meter sample since `resetHistory()`, so a finished recording can draw its full waveform.
    private(set) var history: [Float] = []
    public var errorMessage: String?
    public var needsSettings: Bool { deniedPermission != nil }
    enum Permission { case microphone, speech }
    private(set) var deniedPermission: Permission?

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var finishTimeout: Task<Void, Never>?
    @ObservationIgnored private var sessionID = UUID()
    @ObservationIgnored private var activation: Task<Void, Error>?
    @ObservationIgnored private let authorizeSpeech: () async -> SFSpeechRecognizerAuthorizationStatus
    @ObservationIgnored private let authorizeMicrophone: () async -> Bool

    private let audioSession: (any DictationAudioSession)?

    public init(
        audioSession: (any DictationAudioSession)? = nil,
        authorizeSpeech: @escaping () async -> SFSpeechRecognizerAuthorizationStatus = {
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
            }
        },
        authorizeMicrophone: @escaping () async -> Bool = {
            #if os(macOS)
            await AVCaptureDevice.requestAccess(for: .audio)
            #else
            await AVAudioApplication.requestRecordPermission()
            #endif
        }
    ) {
        self.audioSession = audioSession
        self.authorizeSpeech = authorizeSpeech
        self.authorizeMicrophone = authorizeMicrophone
    }

    #if os(macOS)
    func ownsEngine(_ object: Any?) -> Bool {
        guard let engine else { return false }
        return (object as? AVAudioEngine) === engine
    }
    #endif

    #if DEBUG
    #if targetEnvironment(simulator)
    var simulatedTranscript: String? = ProcessInfo.processInfo.arguments.contains("-uitest-voice-input")
        ? "Dictated test message" : nil
    #else
    var simulatedTranscript: String?
    #endif
    #endif

    public var isBusy: Bool { phase != .idle }

    public func start(localeIdentifier: String) async {
        guard phase == .idle, !Task.isCancelled else { return }
        let id = UUID()
        sessionID = id
        phase = .authorizing
        errorMessage = nil
        deniedPermission = nil

        #if DEBUG
        // Deterministic UI coverage without microphone permissions or language assets.
        if let simulatedTranscript {
            if transcript.isEmpty { transcript = simulatedTranscript }
            levels = (0..<40).map { Float($0 % 8 + 1) / 9 }
            history += levels
            phase = .recording
            return
        }
        #endif

        let authorization = await authorizeSpeech()
        guard sessionID == id else { return }
        guard !Task.isCancelled else { cancel(); return }
        guard authorization == .authorized else {
            if authorization == .denied { deniedPermission = .speech }
            fail("Speech recognition access is required. Allow Speech Recognition for RxCode in Settings.")
            return
        }
        let microphoneAllowed = await authorizeMicrophone()
        guard sessionID == id else { return }
        guard !Task.isCancelled else { cancel(); return }
        guard microphoneAllowed else {
            deniedPermission = .microphone
            fail("Microphone access is required. Allow Microphone access for RxCode in Settings.")
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              recognizer.supportsOnDeviceRecognition else {
            fail("On-device recognition is unavailable for this language on this device. Choose another language and check installed dictation languages in Settings.")
            return
        }
        guard recognizer.isAvailable else {
            fail("Speech recognition is currently unavailable. Please try again.")
            return
        }

        do {
            if let audioSession {
                let activation = audioSession.activateDictation(for: id)
                self.activation = activation
                try await activation.value
                guard sessionID == id else { return }
                guard !Task.isCancelled else { cancel(); return }
            }

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                fail("No microphone is available. Connect a microphone and try again.")
                return
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            self.request = request
            self.recognizer = recognizer
            self.engine = engine
            let previousText = transcript.trimmingCharacters(in: .whitespacesAndNewlines)

            recognitionTask = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal == true
                let message = error?.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == id else { return }
                    if let text, !text.isEmpty {
                        self.transcript = previousText.isEmpty ? text : previousText + "\n" + text
                    }
                    if isFinal {
                        self.cancel()
                    } else if let message {
                        self.fail(message)
                    }
                }
            }

            // Only scalar meter values cross to the main actor; audio stays in the tap.
            Self.installTap(on: input, format: format, request: request) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == id, self.phase == .recording else { return }
                    self.levels.removeFirst()
                    self.levels.append(level)
                    self.history.append(level)
                }
            }
            engine.prepare()
            try engine.start()
            phase = .recording
        } catch {
            guard sessionID == id else { return }
            fail(error.localizedDescription)
        }
    }

    // The audio thread must never inherit MainActor isolation from the composer.
    private nonisolated static func installTap(
        on input: AVAudioInputNode, format: AVAudioFormat, request: SFSpeechAudioBufferRecognitionRequest,
        meter: @escaping @Sendable (Float) -> Void
    ) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            var sum: Float = 0
            for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
            let rms = sqrt(sum / Float(buffer.frameLength))
            let level = max(0, min(1, (20 * log10(max(rms, 0.000_01)) + 55) / 55))
            meter(level)
        }
    }

    /// End microphone capture, then allow the recognizer to deliver the last words.
    public func finish() {
        guard phase == .recording else { return }
        #if DEBUG
        if simulatedTranscript != nil {
            cancel()
            return
        }
        #endif
        phase = .finishing
        stopAudio()
        request?.endAudio()
        let id = sessionID
        finishTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.sessionID == id else { return }
            self.cancel()
        }
    }

    /// Invalidates pending permission requests and late recognition callbacks too.
    public func cancel() {
        stopAudio()
        sessionID = UUID()
        finishTimeout?.cancel()
        finishTimeout = nil
        request?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognizer = nil
        request = nil
        phase = .idle
    }

    func resetHistory() {
        history = []
    }

    public func interrupt() {
        guard isBusy else { return }
        cancel()
    }

    private func fail(_ message: String) {
        cancel()
        errorMessage = message
    }

    private func stopAudio() {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        levels = Array(repeating: 0, count: 40)
        if let activation {
            activation.cancel()
            audioSession?.release(sessionID)
            self.activation = nil
        }
    }
}
