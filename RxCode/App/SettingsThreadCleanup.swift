import Foundation
import RxCodeCore

/// A short-lived catalog for Settings. Keep only the reviewed items, never
/// hydrate every conversation into the workspace's live session state.
struct SettingsThreadCleanup {
    typealias Item = ThreadTemporaryFiles.Item

    struct Thread: Identifiable {
        struct ID: Hashable {
            let workspace: String
            let session: String
        }

        let id: ID
        let title: String
        let location: String
        var items: [Item]
    }

    private struct Workspace {
        let state: AppState
        let projects: [Project]
        let summaries: [ChatSession.Summary]
    }

    private let workspaces: [Workspace]
    private let protectedPaths: [String]

    init(states: [AppState]) async {
        var sources = [Workspace]()
        for state in states {
            guard !Task.isCancelled else { break }
            // Unopened workspaces have a store, but no sidebar snapshot yet.
            let projects = state.isInitialized ? state.projects : await state.persistence.loadProjects()
            var summaries = state.isInitialized ? state.allSessionSummaries : await state.threadStoreReader.loadSummaries()
            var known = Set(summaries.map(\.id))
            for (id, session) in state.sessionStates where !session.messages.isEmpty && known.insert(id).inserted {
                let project = state.projectID(forPromptSession: id) ?? Project.globalChatID
                summaries.append(state.summaryFor(sessionId: id, projectId: project))
            }
            sources.append(Workspace(state: state, projects: projects, summaries: summaries))
        }
        workspaces = sources
        protectedPaths = sources.flatMap { $0.projects.map(\.path) + $0.summaries.compactMap(\.worktreePath) }
    }

    func scan(progress: (Int, Int) -> Void) async -> [Thread] {
        let total = workspaces.reduce(0) { $0 + $1.summaries.count }
        var checked = 0
        var threads = [Thread]()
        for workspace in workspaces {
            let owner = workspace.state.activeWorkspace
            for summary in workspace.summaries {
                guard !Task.isCancelled else { return [] }
                defer {
                    checked += 1
                    if checked.isMultiple(of: 10) || checked == total { progress(checked, total) }
                }
                guard let scope = await scope(for: summary, in: workspace) else { continue }
                let items = await scope.items()
                guard !items.isEmpty else { continue }
                let project = workspace.projects.first { $0.id == summary.projectId }
                let name = project?.name ?? (summary.projectId == Project.globalChatID ? "Chat" : "Removed project")
                threads.append(Thread(
                    id: .init(workspace: owner.id, session: summary.id),
                    title: summary.title.isEmpty ? "Thread \(summary.id.prefix(8))" : summary.title,
                    location: "\(owner.name) · \(name)", items: items
                ))
            }
        }
        return threads
    }

    func delete(_ threads: [Thread]) async -> Set<String> {
        var deleted = Set<String>()
        for thread in threads {
            guard !Task.isCancelled else { break }
            let remaining = thread.items.filter { !deleted.contains($0.id) }
            guard !remaining.isEmpty,
                  let workspace = workspaces.first(where: { $0.state.activeWorkspace.id == thread.id.workspace }),
                  let summary = workspace.summaries.first(where: { $0.id == thread.id.session }),
                  let scope = await scope(for: summary, in: workspace) else { continue }
            deleted.formUnion(await scope.delete(remaining).map(\.id))
        }
        return deleted
    }

    private func scope(for summary: ChatSession.Summary, in workspace: Workspace) async -> AppState.CleanupScope? {
        let state = workspace.state
        let id = summary.id
        func available() -> Bool {
            guard !Task.isCancelled, state.resolveCurrentSessionId(id) == id else { return false }
            guard let session = state.sessionStates[id] else { return true }
            return !session.blocksThreadCleanup
        }
        guard available() else { return nil }
        var messages = state.sessionStates[id]?.messages ?? []
        if messages.isEmpty {
            let cwd = summary.worktreePath ?? workspace.projects.first { $0.id == summary.projectId }?.path ?? ""
            guard let saved = await state.persistence.loadFullSession(summary: summary, cwd: cwd),
                  available() else { return nil }
            messages = saved.messages
        }
        let active = workspaces.flatMap { workspace in
            workspace.state.sessionStates.values.compactMap { $0.blocksThreadCleanup ? $0.messages : nil }
        }
        let worktrees = workspaces.flatMap { $0.state.sessionStates.values.compactMap(\.worktreePath) }
        return AppState.CleanupScope(
            messages: messages, updatedAt: summary.updatedAt,
            protectedPaths: protectedPaths + worktrees, activeThreads: active
        )
    }
}

extension WorkspaceManager {
    func settingsThreadCleanup() async -> SettingsThreadCleanup {
        await SettingsThreadCleanup(states: workspaces.map { appState(for: $0.id) })
    }
}
