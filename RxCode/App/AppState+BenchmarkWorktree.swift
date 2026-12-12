import Foundation
import RxCodeCore

struct BenchmarkWorktreeRemoval {
    let root: String
    let checkout: GitWorktreeService.WorktreeInfo
    let status: String

    var hasChanges: Bool { !status.isEmpty }
}

extension AppState {
    func isWorktreeChatReadOnly(_ id: String?) -> Bool {
        guard let id else { return false }
        if sessionsRemovingWorktree.contains(id) { return true }
        guard let chat = allSessionSummaries.first(where: { $0.id == id }) else { return false }
        return chat.benchmarkID != nil && chat.worktreePath == nil
    }

    /// The regular branch picker can point a chat at another checkout. Only
    /// offer removal for the directory and branch created for this run.
    func benchmarkWorktreeRemoval(for chat: ChatSession.Summary) async throws -> BenchmarkWorktreeRemoval {
        guard let run = chat.benchmarkID, let path = chat.worktreePath, let branch = chat.worktreeBranch,
              let root = sessionProject(id: chat.projectId)?.path,
              let current = allSessionSummaries.first(where: { $0.id == chat.id }),
              current.benchmarkID == run, current.worktreePath == path, current.worktreeBranch == branch else {
            throw PlanningTurnError(message: "This agent’s worktree is no longer attached.")
        }

        let key = run.uuidString.lowercased()
        let directory = AppSupport.bundleScopedURL.appendingPathComponent("worktrees/benchmark/\(key)")
        let folder = URL(fileURLWithPath: path).lastPathComponent
        guard folder.hasPrefix("agent-"), Int(folder.dropFirst(6)) != nil,
              directory.appendingPathComponent(folder).path == path,
              branch == "benchmark/\(key.prefix(12))/\(folder)" else {
            throw PlanningTurnError(message: "Only the original benchmark worktree can be deleted here.")
        }

        let list = try await GitWorktreeService.shared.listWorktrees(baseRepo: URL(fileURLWithPath: root))
        guard let checkout = list.first(where: { $0.path.path == path && $0.branch == branch }),
              !checkout.isMain, !checkout.isLocked, checkout.canOpen else {
            throw PlanningTurnError(message: "The benchmark worktree is missing, locked, or on another branch.")
        }
        let status = try await GitWorktreeService.shared.removalStatus(for: checkout)
        return BenchmarkWorktreeRemoval(root: root, checkout: checkout, status: status)
    }

    func deleteBenchmarkWorktree(
        for chat: ChatSession.Summary, reviewed: BenchmarkWorktreeRemoval, discardChanges: Bool
    ) async throws {
        let path = reviewed.checkout.path.path
        guard let run = chat.benchmarkID, sessionProject(id: chat.projectId)?.path == reviewed.root,
              allSessionSummaries.contains(where: {
                  $0.id == chat.id && $0.benchmarkID == run && $0.worktreePath == path && $0.worktreeBranch == reviewed.checkout.branch
              }),
              !allSessionSummaries.contains(where: { $0.id != chat.id && $0.benchmarkID != nil && $0.worktreePath == path }) else {
            throw PlanningTurnError(message: "This agent’s worktree changed. Review the checkout again.")
        }
        if let failure = await deleteReviewedWorktree(
            reviewed.checkout, at: reviewed.root, reviewedStatus: reviewed.status,
            force: reviewed.hasChanges && discardChanges, alsoDelete: nil
        ) {
            throw PlanningTurnError(message: failure)
        }
    }
}
