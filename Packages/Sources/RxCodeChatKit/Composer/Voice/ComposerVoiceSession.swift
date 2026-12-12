import Foundation
import Observation

/// Drives the iMessage-style composer: idle text field → live recording → review before sending.
@MainActor @Observable
public final class ComposerVoiceSession {
    private static weak var recordingSession: ComposerVoiceSession?

    public static func interruptForCall() {
        recordingSession?.showingSettings = false
        recordingSession?.interrupt()
        recordingSession = nil
    }
    public enum Mode { case idle, recording, review }

    public let speech: ComposerSpeechRecognizer
    private let canRecord: () -> Bool
    let buttonTap: () -> Void
    private let didReview: () -> Void

    public init(speech: ComposerSpeechRecognizer, canRecord: @escaping () -> Bool = { true },
                buttonTap: @escaping () -> Void = {}, didReview: @escaping () -> Void = {}) {
        self.speech = speech
        self.canRecord = canRecord
        self.buttonTap = buttonTap
        self.didReview = didReview
    }

    public private(set) var mode: Mode = .idle
    public var showingSettings = false
    private(set) var startedAt = Date()
    private(set) var duration: TimeInterval = 0
    private(set) var recordedLevels: [Float] = []
    private var originalDraft = ""
    @ObservationIgnored private var pausedAt: Date?
    @ObservationIgnored private var startTask: Task<Void, Never>?

    public var isPresented: Bool { mode != .idle }

    public var draft: String {
        guard !speech.transcript.isEmpty else { return originalDraft }
        let separator = originalDraft.isEmpty || originalDraft.last?.isWhitespace == true ? "" : "\n"
        return originalDraft + separator + speech.transcript
    }

    var hasDraft: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public func begin(draft: String, locale: String) {
        guard canRecord() else { return }
        buttonTap()
        originalDraft = draft
        speech.transcript = ""
        speech.resetHistory()
        recordedLevels = []
        duration = 0
        startedAt = .now
        pausedAt = nil
        mode = .recording
        resume(locale: locale)
    }

    public func resume(locale: String) {
        guard canRecord() else { return }
        if Self.recordingSession !== self { Self.interruptForCall() }
        Self.recordingSession = self
        if let pausedAt {
            startedAt += Date.now.timeIntervalSince(pausedAt)
            self.pausedAt = nil
        }
        startTask = Task { [weak self, speech] in
            await speech.start(localeIdentifier: locale)
            // Authorization can fail before SwiftUI observes an intermediate phase.
            if !Task.isCancelled { self?.captureEnded() }
        }
    }

    /// Recording pauses while the language sheet is open and resumes when it closes.
    public func openSettings() {
        buttonTap()
        showingSettings = true
        guard mode == .recording else { return }
        pausedAt = .now
        startTask?.cancel()
        speech.cancel()
        speech.errorMessage = nil
    }

    /// Ends capture; `captureEnded()` moves to review once the recognizer delivers its last words.
    public func stop() {
        buttonTap()
        duration = Date.now.timeIntervalSince(startedAt)
        if speech.phase == .recording {
            speech.finish()
        } else {
            startTask?.cancel()
            speech.cancel()
            captureEnded()
        }
    }

    /// Backgrounding, audio interruptions and lost input devices keep the partial transcript for review.
    public func interrupt() {
        guard mode == .recording else { return }
        duration = Date.now.timeIntervalSince(startedAt)
        startTask?.cancel()
        speech.cancel()
        captureEnded()
    }

    public func captureEnded() {
        guard mode == .recording, !showingSettings, speech.phase == .idle else { return }
        guard speech.errorMessage == nil || !speech.transcript.isEmpty else {
            mode = .idle
            return
        }
        if duration == 0 { duration = Date.now.timeIntervalSince(startedAt) }
        recordedLevels = Self.downsample(speech.history, to: 32)
        mode = .review
        didReview()
    }

    /// Returns the text that was in the composer before recording started.
    public func discard() -> String {
        mode = .idle
        showingSettings = false
        speech.errorMessage = nil
        startTask?.cancel()
        speech.cancel()
        return originalDraft
    }

    public func endReview() {
        mode = .idle
    }

    private static func downsample(_ samples: [Float], to count: Int) -> [Float] {
        guard !samples.isEmpty else { return Array(repeating: 0.1, count: count) }
        return (0..<count).map { index in
            let lower = index * samples.count / count
            let upper = max(lower + 1, (index + 1) * samples.count / count)
            return samples[lower..<min(upper, samples.count)].max() ?? 0
        }
    }
}
