import RxCodeCore
import SwiftUI

struct GitDeleteWorktreeSheet: View {
    @Environment(AppState.self) private var app
    let store: GitWorkflowStore
    let worktree: GitWorktreeService.WorktreeInfo
    let branch: GitLocalBranch?
    @State private var deleteBranch = false
    @State private var force = false
    @State private var status: String?
    @State private var statusError: String?

    private var inUse: Bool {
        app.allSessionSummaries.contains {
            $0.worktreePath == worktree.path.path &&
                (app.sessionActivity[$0.id]?.isStreaming == true || app.sessionsRemovingWorktree.contains($0.id))
        }
    }

    private var canDelete: Bool {
        guard let status, status.isEmpty || force, !inUse else { return false }
        return store.snapshot.worktrees.contains(worktree) && worktree.canRemove(from: store.root)
    }

    var body: some View {
        GitFormSheet(
            title: "Delete Worktree",
            confirmTitle: force ? "Force Delete" : "Delete",
            progressTitle: "Deleting worktree…",
            canConfirm: canDelete,
            confirmRole: .destructive,
            store: store,
            action: {
                guard let status, canDelete else { return String(localized: "Review this worktree again before deleting it.") }
                let failure = await app.deleteReviewedWorktree(
                    worktree, at: store.root, reviewedStatus: status,
                    force: force, alsoDelete: deleteBranch ? branch : nil
                )
                if failure != nil { await loadStatus() }
                return failure
            }
        ) {
            Section {
                LabeledContent("Worktree") {
                    Text(verbatim: worktree.path.path).textSelection(.enabled)
                }
                if !worktree.branch.isEmpty {
                    LabeledContent("Branch", value: worktree.branch)
                } else {
                    LabeledContent("Detached HEAD", value: String(worktree.head.prefix(12)))
                }
            } footer: {
                if inUse {
                    Text("An agent is using this worktree. Wait for it to finish before deleting.")
                } else if worktree.branch.isEmpty {
                    Text("Create a branch first to keep commits that only exist in this detached checkout.")
                } else if !deleteBranch {
                    Text("The local branch and its commits will be kept.")
                }
            }

            if let statusError {
                Section {
                    Text(verbatim: statusError).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Retry") { Task { await loadStatus() } }
                }
            } else if let status, !worktree.isPrunable {
                WorktreeRemovalFiles(status: status, force: $force)
            }
            if let branch {
                Section {
                    Toggle("Also delete local branch “\(branch.name)”", isOn: $deleteBranch)
                        .toggleStyle(.checkbox)
                } footer: {
                    Text("Deleting a local branch can discard unmerged commits.")
                }
            }
        }
        .task(id: worktree) { await loadStatus() }
        .frame(minHeight: 430, idealHeight: 510, maxHeight: .infinity)
        .overlay { GitOperationOverlay(operation: status == nil && statusError == nil ? "Checking worktree…" : nil) }
    }

    private func loadStatus() async {
        status = nil
        statusError = nil
        force = false
        deleteBranch = false
        do {
            let files = try await GitWorktreeService.shared.removalStatus(for: worktree)
            try Task.checkCancellation()
            status = files
        } catch {
            if !Task.isCancelled { statusError = error.localizedDescription }
        }
    }
}

struct WorktreeRemovalFiles: View {
    let status: String
    @Binding var force: Bool

    var body: some View {
        Section {
            if !status.isEmpty {
                ScrollView {
                    Text(verbatim: status).font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 95)
            }
            Toggle("Force delete worktree", isOn: $force)
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("git-force-delete-worktree")
        } header: {
            Text(status.isEmpty ? "Removal options" : "Local files and changes")
        } footer: {
            Text("Force deletion permanently discards uncommitted changes, untracked files and ignored files in this worktree.")
        }
    }
}
