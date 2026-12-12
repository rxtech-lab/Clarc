import AppKit
import Foundation
import RxCodeCore

/// What the Git window's sidebar points the content column at.
enum GitSidebarItem: Hashable {
    case localChanges
    case allCommits
    case branch(String)
    case remoteBranch(String)
    case tag(String)
    case stash(String)
    case worktree(String)

    /// Tags have their own history. Branches are highlighted in the shared graph.
    var historyRef: String? {
        switch self {
        case .tag(let name): "refs/tags/\(name)"
        default: nil
        }
    }

    func branchTip(in snapshot: GitRepositorySnapshot) -> String? {
        switch self {
        case .branch(let name): snapshot.localBranches.first { $0.name == name }?.tip
        case .remoteBranch(let name): snapshot.remoteBranches.first { $0.refName == name }?.tip
        default: nil
        }
    }

    func exists(in snapshot: GitRepositorySnapshot) -> Bool {
        switch self {
        case .branch, .remoteBranch: branchTip(in: snapshot) != nil
        case .tag(let name): snapshot.tags.contains { $0.name == name }
        case .stash(let selector): snapshot.stashes.contains { $0.selector == selector }
        case .worktree(let path): snapshot.worktrees.contains { $0.id == path }
        case .allCommits, .localChanges: true
        }
    }

    var showsHistory: Bool {
        switch self {
        case .localChanges, .stash, .worktree: false
        default: true
        }
    }
}

enum GitPushSource {
    case branch(GitLocalBranch)
    case tag(GitTag)
}

struct GitAmendDraft {
    let commit: GitCommit
    let branch: String?
    let message: String
    let changes: GitChangedFiles<GitCommitFile>
    var files: [GitCommitFile] { changes.files }

    static func load(head: String, branch: String?, at root: String) async -> Self? {
        async let originalMessage = GitRepositoryLoader.commitMessage(for: head, at: root)
        guard let commit = await GitRepositoryLoader.history(at: root, ref: head, limit: 1).first,
              !Task.isCancelled else { return nil }
        let changes = await GitChangedFiles.load(in: commit, at: root, prefix: "c:")
        guard let message = await originalMessage else { return nil }
        return Self(commit: commit, branch: branch, message: message, changes: changes)
    }
}

/// Flows presented in their own sheets.
enum GitSheet: Identifiable {
    case commit(amend: GitAmendDraft? = nil)
    case pull
    case push(GitPushSource)
    case createBranch(startPoint: String, label: String)
    case renameBranch(String)
    case deleteBranches([GitLocalBranch], remotes: [GitRemoteBranch])
    case addWorktree(branch: String?)
    case deleteWorktree(GitWorktreeService.WorktreeInfo, branch: GitLocalBranch?)
    case createTag(target: String, label: String)
    case reword(GitCommit)
    case interactiveRebase(base: GitCommit, steps: [GitRebaseStep])
    case stash
    case editGitIgnore(patterns: [String])
    case addRemote
    case searchTags
    case createPullRequest(GitPullRequestTarget)

    var id: String {
        switch self {
        case .commit(let amend): amend == nil ? "commit" : "amend"
        case .pull: "pull"
        case .push(.branch(let branch)): "push-branch-\(branch.name)"
        case .push(.tag(let tag)): "push-tag-\(tag.name)"
        case .createBranch(let start, _): "branch-\(start)"
        case .renameBranch(let name): "rename-\(name)"
        case .deleteBranches(let branches, _): "delete-branches-\(branches.map(\.name).joined(separator: " "))"
        case .addWorktree: "add-worktree"
        case .deleteWorktree(let worktree, _): "delete-worktree-\(worktree.id)"
        case .createTag(let target, _): "tag-\(target)"
        case .reword(let commit): "reword-\(commit.id)"
        case .interactiveRebase(let base, _): "rebase-\(base.id)"
        case .stash: "stash"
        case .editGitIgnore: "gitignore"
        case .addRemote: "remote"
        case .searchTags: "search-tags"
        case .createPullRequest(let target): "pull-request-\(target.repository)-\(target.branch)"
        }
    }
}

/// Destructive actions that need explicit confirmation.
enum GitConfirmation: Identifiable {
    case reset(GitCommit, GitWorkflow.ResetMode)
    case deleteRemoteBranch(GitRemoteBranch)
    case deleteTag(String)
    case dropStash(GitStash)
    case discard([GitChangeFile])
    case removeRemote(String)

    var id: String {
        switch self {
        case .reset(let commit, let mode): "reset-\(mode.rawValue)-\(commit.id)"
        case .deleteRemoteBranch(let branch): "delete-remote-\(branch.id)"
        case .deleteTag(let name): "delete-tag-\(name)"
        case .dropStash(let stash): "drop-\(stash.id)"
        case .discard(let files): "discard-\(files.map(\.id).joined(separator: ","))"
        case .removeRemote(let name): "remove-remote-\(name)"
        }
    }
}

struct GitHubCheckout: Equatable {
    let repository: String
    let branch: String?
    /// Remote the GitHub repository was resolved from (e.g. `origin`).
    var remote: String = "origin"
    /// Branch `remote/HEAD` points at, used as the PR base.
    var defaultBranch: String?
}

/// A pushed branch that has no pull request yet.
struct GitPullRequestTarget: Equatable, Hashable {
    /// `owner/repo` on GitHub.
    let repository: String
    /// Branch name on the remote (the PR head).
    let branch: String
    /// Branch the PR merges into; nil lets the server use the repo default.
    let base: String?
    let remote: String
}

/// Repository state for one Git workflow window: refs, the commit graph, and
/// the operation currently running.
@MainActor @Observable
final class GitWorkflowStore {
    static let pageSize = 400

    let root: String
    private let projectID: UUID?
    private let projectPath: String
    private(set) var snapshot = GitRepositorySnapshot()
    private(set) var gitHubCheckout: GitHubCheckout?
    private(set) var commits: [GitCommit] = []
    private(set) var rows: [GitGraphRow] = []
    private(set) var graphWidth = 1
    private(set) var isLoadingHistory = false
    private(set) var canLoadMore = false
    /// Commits on the current branch within the loaded history, used to decide
    /// which history-editing actions apply.
    private(set) var headAncestors: Set<String> = []
    private(set) var highlightedCommits: Set<String>?
    private(set) var limit = GitWorkflowStore.pageSize
    var sidebarSelection: Set<GitSidebarItem> = [.allCommits] {
        didSet {
            let previous = oldValue.count == 1 ? oldValue.first : .allCommits
            guard previous != selection else { return }
            if previous?.historyRef != selection.historyRef { limit = Self.pageSize }
            selectedCommitID = loadedBranchTip(in: commits)
            updateBranchHighlight()
        }
    }
    var selection: GitSidebarItem {
        get { sidebarSelection.count == 1 ? sidebarSelection.first ?? .allCommits : .allCommits }
        set { sidebarSelection = [newValue] }
    }
    var selectedCommitID: String?
    var selectAllFilesInStagedPane: Bool?
    @ObservationIgnored weak var stagedFileList: NSView?

    var operation: LocalizedStringResource?
    var failure: GitOperationFailure?
    var sheet: GitSheet?
    var confirmation: GitConfirmation?
    /// PR status for ``gitHubCheckout``'s branch, set by the window's lookup.
    private(set) var pullRequestStatus: (checkout: GitHubCheckout, presence: BranchPullRequestPresence?)?
    @ObservationIgnored private var snapshotToken = UUID()
    @ObservationIgnored private var historyToken = UUID()
    @ObservationIgnored private var fetchTask: Task<String?, Never>?

    init(root: String, projectID: UUID? = nil, projectPath: String? = nil) {
        self.root = root
        self.projectID = projectID
        self.projectPath = projectPath ?? root
    }

    var selectedCommit: GitCommit? {
        guard let selectedCommitID else { return nil }
        return commits.first { $0.id == selectedCommitID }
    }

    var currentBranch: GitLocalBranch? { snapshot.currentLocalBranch }

    /// Human-readable label for HEAD, used when creating branches or tags from
    /// sidebar sections or the toolbar.
    var headTargetLabel: String {
        if let branch = snapshot.currentBranch {
            return branch
        }
        if let head = snapshot.headCommit {
            return String(head.prefix(7))
        }
        return "HEAD"
    }

    func presentCreateBranchFromHead() {
        sheet = .createBranch(startPoint: "HEAD", label: headTargetLabel)
    }

    func presentDeleteBranches(_ branches: [GitLocalBranch]) {
        guard !branches.isEmpty else { return }
        var seen = Set<GitRemoteBranch>()
        let remotes = branches.flatMap(snapshot.remoteBranches(for:)).filter { seen.insert($0).inserted }
        sheet = .deleteBranches(branches, remotes: remotes)
    }

    func canOpenWorktree(_ worktree: GitWorktreeService.WorktreeInfo) -> Bool {
        worktree.canOpen && worktree.id != root
    }

    func presentDeleteWorktree(_ worktree: GitWorktreeService.WorktreeInfo) {
        guard worktree.canRemove(from: root) else { return }
        sheet = .deleteWorktree(worktree, branch: snapshot.localBranches.first { $0.name == worktree.branch })
    }

    func presentCreateTagAtHead() {
        let target = snapshot.headCommit ?? "HEAD"
        let label: String
        if let head = snapshot.headCommit, let commit = commits.first(where: { $0.id == head }) {
            label = "\(commit.shortID) \(commit.subject)"
        } else if let branch = snapshot.currentBranch, let head = snapshot.headCommit {
            label = "\(branch) (\(String(head.prefix(7))))"
        } else {
            label = headTargetLabel
        }
        sheet = .createTag(target: target, label: label)
    }

    /// PR status for the current checkout, or nil while unknown or stale.
    var pullRequestPresence: BranchPullRequestPresence? {
        guard let pullRequestStatus, pullRequestStatus.checkout == gitHubCheckout else { return nil }
        return pullRequestStatus.presence
    }

    func setPullRequestPresence(_ presence: BranchPullRequestPresence?, for checkout: GitHubCheckout) {
        pullRequestStatus = (checkout, presence)
    }

    /// The current branch when it has been pushed to GitHub but has no pull
    /// request yet — the cue for the toolbar and sidebar "Create PR" prompts.
    var pullRequestSuggestion: GitPullRequestTarget? {
        guard let checkout = gitHubCheckout, let branch = checkout.branch,
              let local = currentBranch, local.upstream != nil, !local.isRemoteUpstreamGone,
              pullRequestPresence == .missing,
              branch != checkout.defaultBranch else { return nil }
        return GitPullRequestTarget(
            repository: checkout.repository,
            branch: branch,
            base: checkout.defaultBranch,
            remote: checkout.remote
        )
    }

    var defaultRemote: String? {
        snapshot.remotes.contains("origin") ? "origin" : snapshot.remotes.first
    }

    func checkout(_ item: GitSidebarItem) {
        let name: String
        let switchBranch: () async -> String?
        switch item {
        case .branch(let local):
            guard snapshot.localBranches.contains(where: { $0.name == local && !$0.isCurrent }) else { return }
            name = local
            switchBranch = { await GitWorkflow.checkout(local, at: self.root) }
        case .remoteBranch(let ref):
            guard let remote = snapshot.remoteBranches.first(where: { $0.refName == ref }) else { return }
            name = remote.name
            switchBranch = {
                await GitWorkflow.checkout(remote: remote, localBranches: self.snapshot.localBranches, at: self.root)
            }
        default:
            return
        }
        perform("Switching branch…") {
            if let failure = await switchBranch() { return failure }
            self.selection = .branch(name)
            self.selectedCommitID = nil
            return nil
        }
    }

    func isOnCurrentBranch(_ commit: GitCommit) -> Bool {
        headAncestors.contains(commit.id)
    }

    func fetchRemotes(inBackground: Bool = false) async -> String? {
        if let fetchTask { return await fetchTask.value }
        // A foreground request can join an already running background fetch.
        let task = Task { [root] in
            await GitHelper.$includeCommandInFailure.withValue(true) {
                await GitWorkflow.fetch(at: root, inBackground: inBackground)
            }
        }
        fetchTask = task
        defer { fetchTask = nil }
        return await task.value
    }

    func fetchRemotesPeriodically(every interval: Duration = .seconds(60)) async {
        guard !snapshot.remotes.isEmpty else { return }
        while !Task.isCancelled {
            if operation == nil, sheet == nil, confirmation == nil {
                let previous = snapshot
                _ = await fetchRemotes(inBackground: true)
                guard !Task.isCancelled else { return }
                // A multi-remote fetch can update some refs even when another remote fails.
                await reloadSnapshot()
                if snapshot.remoteBranches != previous.remoteBranches || snapshot.tags != previous.tags {
                    await reloadHistory()
                }
            }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    func reload() async {
        await reloadSnapshot()
        await reloadHistory()
    }

    func reloadAfterStatusChange() async {
        let previous = snapshot
        await reloadSnapshot()
        guard previous.headCommit != snapshot.headCommit || previous.currentBranch != snapshot.currentBranch ||
              previous.localBranches != snapshot.localBranches || previous.remoteBranches != snapshot.remoteBranches ||
              previous.tags != snapshot.tags || previous.stashes != snapshot.stashes else { return }
        await reloadHistory()
    }

    /// Worktrees can change externally while the current checkout's files stay identical.
    func reloadWorktrees() async {
        let token = snapshotToken
        guard let worktrees = try? await GitWorktreeService.shared.listWorktrees(baseRepo: URL(fileURLWithPath: root)),
              !Task.isCancelled, token == snapshotToken, snapshot.worktrees != worktrees else { return }
        snapshot.worktrees = worktrees
        if !selection.exists(in: snapshot) { selection = .allCommits }
    }

    private func reloadSnapshot() async {
        let token = UUID()
        snapshotToken = token
        let newSnapshot = await GitRepositoryLoader.snapshot(at: root)
        guard token == snapshotToken, !Task.isCancelled else { return }
        let newGitHubCheckout = await loadGitHubCheckout(in: newSnapshot)
        guard token == snapshotToken, !Task.isCancelled else { return }
        if snapshot != newSnapshot {
            let followedBranch = snapshot.currentBranch.map { selection == .branch($0) } == true
            let previousTip = selection.branchTip(in: snapshot)
            snapshot = newSnapshot
            headAncestors = ancestors(of: newSnapshot.headCommit, in: commits)
            if followedBranch, let current = newSnapshot.currentBranch, selection != .branch(current) {
                selection = .branch(current)
            } else {
                let remaining = sidebarSelection.filter { $0.exists(in: newSnapshot) }
                if remaining != sidebarSelection {
                    sidebarSelection = remaining.isEmpty ? [.allCommits] : remaining
                }
            }
            if selectedCommitID == previousTip, previousTip != selection.branchTip(in: newSnapshot) {
                selectedCommitID = nil
            }
            updateBranchHighlight()
        }
        if gitHubCheckout != newGitHubCheckout { gitHubCheckout = newGitHubCheckout }
    }

    private func loadGitHubCheckout(in snapshot: GitRepositorySnapshot) async -> GitHubCheckout? {
        let branch = snapshot.currentLocalBranch
        let preferredRemotes = [branch?.upstreamRemote, "origin"].compactMap { $0 }
        var checked = Set<String>()
        for remote in preferredRemotes + snapshot.remotes
        where snapshot.remotes.contains(remote) && checked.insert(remote).inserted {
            guard !Task.isCancelled else { return nil }
            guard let url = await GitHelper.run(["remote", "get-url", "--", remote], at: root),
                  let repository = parseGitHubOwnerRepo(from: url) else { continue }
            let defaultBranch = await AppState.remoteDefaultBranch(remote: remote, at: root)
            let branchPrefix = "refs/heads/"
            if branch?.upstreamRemote == remote, let upstreamRef = branch?.upstreamRef, upstreamRef.hasPrefix(branchPrefix) {
                return GitHubCheckout(
                    repository: repository,
                    branch: String(upstreamRef.dropFirst(branchPrefix.count)),
                    remote: remote,
                    defaultBranch: defaultBranch
                )
            }
            return GitHubCheckout(
                repository: repository,
                branch: branch?.name ?? snapshot.currentBranch,
                remote: remote,
                defaultBranch: defaultBranch
            )
        }
        return nil
    }

    func loadMore() async {
        guard canLoadMore, !isLoadingHistory else { return }
        limit += Self.pageSize
        await reloadHistory()
    }

    func reloadHistory() async {
        let token = UUID()
        historyToken = token
        guard selection.showsHistory else {
            isLoadingHistory = false
            return
        }
        isLoadingHistory = true
        defer { if token == historyToken { isLoadingHistory = false } }
        let item = selection
        let newCommits = await GitRepositoryLoader.history(
            at: root, ref: item.historyRef, limit: limit, including: item.branchTip(in: snapshot)
        )
        guard token == historyToken, selection == item, !Task.isCancelled else { return }
        limit = max(limit, newCommits.count)
        apply(newCommits)
    }

    private func apply(_ newCommits: [GitCommit]) {
        canLoadMore = newCommits.count >= limit
        if !newCommits.contains(where: { $0.id == selectedCommitID }) {
            switch selection {
            case .branch, .remoteBranch:
                selectedCommitID = loadedBranchTip(in: newCommits)
            default:
                selectedCommitID = newCommits.first?.id
            }
        }
        guard newCommits != commits else { return }
        commits = newCommits
        rows = GitGraphLayout.layout(newCommits)
        graphWidth = max(1, rows.map(\.width).max() ?? 1)
        headAncestors = ancestors(of: snapshot.headCommit, in: newCommits)
        updateBranchHighlight()
    }

    private func loadedBranchTip(in commits: [GitCommit]) -> String? {
        guard let tip = selection.branchTip(in: snapshot), commits.contains(where: { $0.id == tip }) else { return nil }
        return tip
    }

    private func updateBranchHighlight() {
        highlightedCommits = selection.branchTip(in: snapshot).map { tip in
            tip == snapshot.headCommit ? headAncestors : ancestors(of: tip, in: commits)
        }
    }

    private func ancestors(of head: String?, in commits: [GitCommit]) -> Set<String> {
        guard let head else { return [] }
        let byID = Dictionary(commits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var visited: Set<String> = []
        var stack = [head]
        while let id = stack.popLast() {
            guard !visited.contains(id), let commit = byID[id] else { continue }
            visited.insert(id)
            stack.append(contentsOf: commit.parents)
        }
        return visited
    }

    /// Loads the commits from `commit` through HEAD and opens the interactive rebase sheet.
    func beginInteractiveRebase(from commit: GitCommit) {
        guard operation == nil else { return }
        operation = "Preparing rebase…"
        Task {
            let steps = await GitWorkflow.rebaseSteps(from: commit, at: root)
            operation = nil
            if let steps {
                sheet = .interactiveRebase(base: commit, steps: steps)
            } else {
                failure = GitOperationFailure(
                    output: String(localized: "Interactive rebase needs a commit on the current branch with no merge commits after it."),
                    operation: "Interactive Rebase"
                )
            }
        }
    }

    func repairProject(in appState: AppState) -> Project? {
        appState.projects.first { $0.id == projectID }
            ?? appState.projects.first { $0.path == projectPath }
    }

    func startRepair(
        failure: GitOperationFailure?, model: AgentModel, project: Project, using appState: AppState, in window: WindowState
    ) async throws {
        async let currentBranch = GitHelper.currentBranch(at: root)
        async let pending = GitRepositoryLoader.pendingOperation(at: root)
        let unmerged = await GitHelper.run(["diff", "--cached", "--name-only", "--diff-filter=U", "--"], at: root)?
            .trimmingCharacters(in: .newlines) ?? ""
        let hasConflicts = !unmerged.isEmpty
        guard failure != nil || hasConflicts else {
            throw AppError.streamFailed(String(localized: "There are no unresolved conflicts in this checkout."))
        }
        let projectDirectory = URL(fileURLWithPath: project.path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let checkout = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        window.selectedProject = project
        window.sessionAgentProvider = model.provider
        window.sessionModel = model.id
        window.sessionPermissionMode = .auto
        let branch = await currentBranch
        if checkout != projectDirectory {
            window.pendingWorktreePath = root
            window.pendingWorktreeBranch = branch
        }
        let message = await GitOperationFailure.repairMessage(
            failure: failure, root: root, branch: branch, pending: pending, unmerged: unmerged
        )
        let prompt = GitOperationFailure.repairPrompt(message: message, hasConflicts: hasConflicts)
        // Keep the repair accessible in Archived without publishing a temporary project row.
        guard await appState.sendPrompt(prompt, displayText: message, startArchived: true, in: window) != nil else {
            throw AppError.streamFailed(String(localized: "The Git repair agent couldn't start."))
        }
    }

    /// Runs an operation behind the window's progress overlay, then reloads.
    func perform(_ label: LocalizedStringResource, action: @escaping () async -> String?) {
        guard operation == nil else { return }
        operation = label
        Task {
            let failure = await GitOperationFailure.run(label, action: action)
            await reload()
            operation = nil
            self.failure = failure
        }
    }
}
