import AVFAudio

/// Orders pairing and dictation changes to the process-wide audio session.
@MainActor
final class MobileAudioSession {
    static let shared = MobileAudioSession()
    private var pending: Task<Void, Never>?
    private var owner: UUID?

    func waitForPendingChanges() async {
        await pending?.value
    }

    func activate(for id: UUID, category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                  options: AVAudioSession.CategoryOptions) -> Task<Void, Error> {
        let previous = pending
        let activation = Task {
            await previous?.value
            try Task.checkCancellation()
            try await Self.activate(category: category, mode: mode, options: options)
            owner = id
        }
        pending = Task { _ = await activation.result }
        return activation
    }

    func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = pending
        pending = Task {
            await previous?.value
            await operation()
        }
    }

    func release(_ id: UUID) {
        enqueue { [self] in
            guard owner == id else { return }
            await Self.deactivate()
            owner = nil
        }
    }

    private struct ActivationError: LocalizedError {
        var errorDescription: String? { "The audio session could not be activated." }
    }

    @concurrent private static func activate(category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                                             options: AVAudioSession.CategoryOptions) async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(category, mode: mode, options: options)
        if #available(iOS 27, *) {
            guard try await session.activate(options: []) else {
                throw ActivationError()
            }
        } else {
            try session.setActive(true)
        }
    }

    @concurrent private static func deactivate() async {
        let session = AVAudioSession.sharedInstance()
        if #available(iOS 27, *) {
            _ = try? await session.deactivate(options: .notifyOthersOnDeactivation)
        } else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
