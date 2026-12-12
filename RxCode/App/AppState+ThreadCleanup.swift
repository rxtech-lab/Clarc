import Foundation
import RxCodeCore

extension SessionStreamState {
    var blocksThreadCleanup: Bool {
        isStreaming || isLoadingFromDisk || !liveBackgroundTaskIds.isEmpty
    }
}

extension AppState {
    /// Capture live state again after consent. A different stream must never
    /// inherit an outstanding cleanup request, even on the same thread.
    struct CleanupScope {
        let messages: [ChatMessage]
        let end: Date
        let protectedPaths: [String]
        let activeThreads: [[ChatMessage]]

        init?(messages: [ChatMessage], updatedAt: Date?, streaming: Bool = false,
              protectedPaths: [String], activeThreads: [[ChatMessage]]) {
            guard let last = messages.last else { return nil }
            self.messages = messages
            self.end = streaming ? .now : max(updatedAt ?? .distantPast, last.timestamp.addingTimeInterval(last.duration ?? 0))
            self.protectedPaths = protectedPaths
            self.activeThreads = activeThreads
        }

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

        func delete(_ items: [ThreadTemporaryFiles.Item]) async -> [ThreadTemporaryFiles.Item] {
            await ThreadTemporaryFiles().delete(
                items, messages: messages, through: end, protectedPaths: protectedPaths, activeThreads: activeThreads
            )
        }
    }

    func cleanupScope(for sessionKey: String, requestingStream: UUID? = nil) -> CleanupScope? {
        let id = resolveCurrentSessionId(sessionKey)
        guard let state = sessionStates[id], !state.isLoadingFromDisk, state.liveBackgroundTaskIds.isEmpty,
              state.isStreaming == (requestingStream != nil),
              requestingStream == nil || state.activeStreamId == requestingStream else { return nil }
        let summary = allSessionSummaries.first { $0.id == id }
        let paths = projects.map(\.path) + allSessionSummaries.compactMap(\.worktreePath)
            + sessionStates.values.compactMap(\.worktreePath)
        let active = sessionStates.compactMap { key, other in
            key != id && other.blocksThreadCleanup ? other.messages : nil
        }
        return CleanupScope(messages: state.messages, updatedAt: summary?.updatedAt, streaming: state.isStreaming,
                            protectedPaths: paths, activeThreads: active)
    }
}
