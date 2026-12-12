import Foundation
import RxCodeCore

extension AppState {
    /// Capture live state again after consent. A different stream must never
    /// inherit an outstanding cleanup request, even on the same thread.
    struct CleanupScope {
        let messages: [ChatMessage]
        let end: Date
        let protectedPaths: [String]
        let activeThreads: [[ChatMessage]]

        func items() async -> [ThreadTemporaryFiles.Item] {
            await ThreadTemporaryFiles().candidates(
                messages: messages, through: end, protectedPaths: protectedPaths, activeThreads: activeThreads
            )
        }

        func trash(_ items: [ThreadTemporaryFiles.Item]) async -> [ThreadTemporaryFiles.Item] {
            await ThreadTemporaryFiles().moveToTrash(
                items, messages: messages, through: end, protectedPaths: protectedPaths, activeThreads: activeThreads
            )
        }
    }

    func cleanupScope(for sessionKey: String, requestingStream: UUID? = nil) -> CleanupScope? {
        let id = resolveCurrentSessionId(sessionKey)
        guard let state = sessionStates[id], !state.isLoadingFromDisk, state.liveBackgroundTaskIds.isEmpty,
              state.isStreaming == (requestingStream != nil),
              requestingStream == nil || state.activeStreamId == requestingStream,
              let last = state.messages.last else { return nil }
        let summary = allSessionSummaries.first { $0.id == id }
        let end = state.isStreaming ? Date.now : max(summary?.updatedAt ?? .distantPast, last.timestamp.addingTimeInterval(last.duration ?? 0))
        let paths = projects.map(\.path) + allSessionSummaries.compactMap(\.worktreePath)
            + sessionStates.values.compactMap(\.worktreePath)
        let active = sessionStates.compactMap { key, other in
            key != id && (other.isStreaming || !other.liveBackgroundTaskIds.isEmpty) ? other.messages : nil
        }
        return CleanupScope(messages: state.messages, end: end, protectedPaths: paths, activeThreads: active)
    }
}
