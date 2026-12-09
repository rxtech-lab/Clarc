import RxCodeCore
import SwiftUI

struct GitWorkflowSidebar: View {
    private static let tagPageSize = 10

    @Bindable var store: GitWorkflowStore
    var openWorktree: (GitWorktreeService.WorktreeInfo) -> Void = { _ in }
    @Environment(RepositoryStatus.self) private var repository
    @State private var filter = ""
    @State private var branchesExpanded = true
    @State private var remotesExpanded = false
    @State private var tagsExpanded = false
    @State private var stashesExpanded = true
    @State private var worktreesExpanded = true
    @State private var visibleTagCount = Self.tagPageSize
    @State private var branchWithMissingUpstream: GitLocalBranch?

    private var changeCount: Int {
        guard case .ready(let tree) = repository.state else { return 0 }
        if tree.changes.trees != nil { return tree.changes.changedPathCount }
        return Set(tree.changes.unstaged.map(\.displayPath) + tree.changes.staged.map(\.displayPath)).count
    }

    private func matches(_ name: String) -> Bool {
        filter.isEmpty || name.localizedCaseInsensitiveContains(filter)
    }

    private var remoteGroups: [(remote: String, branches: [GitRemoteBranch])] {
        let grouped = Dictionary(grouping: store.snapshot.remoteBranches.filter { matches($0.refName) }, by: \.remote)
        return store.snapshot.remotes.map { ($0, grouped[$0] ?? []) }
    }

    private var filteredTags: [GitTag] {
        filter.isEmpty ? store.snapshot.tags : store.snapshot.tags.filter { matches($0.name) }
    }

    private var visibleWorktrees: [GitWorktreeService.WorktreeInfo] {
        store.snapshot.worktrees.filter { worktree in
            if worktree.isMain && !store.canOpenWorktree(worktree) { return false }
            return matches(worktree.branch) || matches(worktree.id)
                || (worktree.isMain && matches(String(localized: "Main Worktree")))
        }
    }

    var body: some View {
        List(selection: $store.sidebarSelection) {
            Section("Workspace") {
                Label {
                    HStack {
                        Text("Local Changes")
                        Spacer()
                        if changeCount > 0 {
                            Text("\(changeCount)").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                } icon: { Image(systemName: "pencil.and.list.clipboard") }
                .themedListRow(GitSidebarItem.localChanges, selection: store.sidebarSelection)
                Label("All Commits", systemImage: "point.3.connected.trianglepath.dotted")
                    .themedListRow(GitSidebarItem.allCommits, selection: store.sidebarSelection)
            }

            TextField("Filter refs", text: $filter)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            Section(isExpanded: $branchesExpanded) {
                let suggestion = store.pullRequestSuggestion
                ForEach(store.snapshot.localBranches.filter { matches($0.name) }) { branch in
                    GitBranchRow(branch: branch, onShowUpstreamWarning: { branchWithMissingUpstream = $0 },
                                 pullRequestSuggestion: branch.isCurrent ? suggestion : nil) { target in
                        GitPullRequestTipLedger.dismiss(target)
                        store.sheet = .createPullRequest(target)
                    }
                    .themedListRow(GitSidebarItem.branch(branch.name), selection: store.sidebarSelection)
                }
            } header: {
                Text("Branches")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("git-branches-header")
                    .contextMenu {
                        GitBranchesSectionContextMenu(store: store)
                    }
            }

            Section {
                GitRefGroupHeader("Worktrees", isExpanded: $worktreesExpanded) {
                    Button { store.sheet = .addWorktree(branch: nil) } label: { Image(systemName: "plus") }
                        .help("Add Worktree")
                        .accessibilityLabel("Add Worktree")
                }
                if worktreesExpanded {
                    ForEach(visibleWorktrees) { worktree in
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Group {
                                    if worktree.isMain {
                                        Text("Main Worktree")
                                    } else {
                                        Text(worktree.branch.isEmpty ? worktree.path.lastPathComponent : worktree.branch)
                                    }
                                }
                                .lineLimit(1)
                                Text(worktree.path.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        } icon: {
                            Image(systemName: worktree.isLocked ? "lock" : "folder")
                        }
                        .help(worktree.path.path)
                        .themedListRow(GitSidebarItem.worktree(worktree.id), selection: store.sidebarSelection)
                        .accessibilityIdentifier(worktree.isMain ? "git-main-worktree" : "git-worktree-\(worktree.id)")
                    }
                }
            }

            Section {
                GitRefGroupHeader("Remotes", isExpanded: $remotesExpanded) {
                    Button { store.sheet = .addRemote } label: { Image(systemName: "plus") }
                        .help("Add Remote")
                        .accessibilityLabel("Add Remote")
                }
                if remotesExpanded {
                    ForEach(remoteGroups, id: \.remote) { group in
                        DisclosureGroup {
                            ForEach(group.branches) { branch in
                                Label(branch.name, systemImage: "arrow.triangle.branch")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .themedListRow(GitSidebarItem.remoteBranch(branch.refName), selection: store.sidebarSelection)
                            }
                        } label: {
                            Label(group.remote, systemImage: "cloud")
                                .listItemTint(.fixed(ClaudeTheme.accent))
                                .contextMenu {
                                    Button("Remove Remote…", role: .destructive) { store.confirmation = .removeRemote(group.remote) }
                                }
                        }
                    }
                }
            }

            Section {
                GitRefGroupHeader("Tags", isExpanded: $tagsExpanded) {
                    if !store.snapshot.tags.isEmpty {
                        Button { store.sheet = .searchTags } label: { Image(systemName: "magnifyingglass") }
                            .help("Search Tags")
                            .accessibilityLabel("Search Tags")
                    }
                }
                .accessibilityIdentifier("git-tags-header")
                .contextMenu {
                    GitTagsSectionContextMenu(store: store)
                }
                if tagsExpanded {
                    let tags = filteredTags
                    ForEach(tags.prefix(visibleTagCount)) { tag in
                        GitTagRow(tag: tag)
                            .padding(.leading, 12)
                            .themedListRow(GitSidebarItem.tag(tag.name), selection: store.sidebarSelection)
                    }
                    if tags.count > visibleTagCount {
                        let nextCount = min(Self.tagPageSize, tags.count - visibleTagCount)
                        Button("Show \(nextCount) More") { visibleTagCount += nextCount }
                            .buttonStyle(.link)
                            .padding(.leading, 12)
                    }
                }
            }

            if !store.snapshot.stashes.isEmpty {
                Section("Stashes", isExpanded: $stashesExpanded) {
                    ForEach(store.snapshot.stashes) { stash in
                        Label {
                            Text(stash.message).lineLimit(1)
                        } icon: { Image(systemName: "archivebox") }
                        .help(stash.selector)
                        .themedListRow(GitSidebarItem.stash(stash.selector), selection: store.sidebarSelection)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: GitSidebarItem.self) { items in
            if items.count == 1 {
                menu(for: items.first)
            } else {
                let branches = selectedLocalBranches(in: items)
                if !branches.isEmpty {
                    Button("Delete \(branches.count) Branches…", role: .destructive) { store.presentDeleteBranches(branches) }
                }
            }
        } primaryAction: { items in
            guard items.count == 1, let item = items.first else { return }
            if case .worktree(let path) = item,
               let worktree = store.snapshot.worktrees.first(where: { $0.id == path }) {
                openWorktree(worktree)
            } else {
                store.checkout(item)
            }
        }
        .onDeleteCommand {
            if case .worktree(let path) = store.selection,
               let worktree = store.snapshot.worktrees.first(where: { $0.id == path }) {
                store.presentDeleteWorktree(worktree)
            } else {
                store.presentDeleteBranches(selectedLocalBranches(in: store.sidebarSelection))
            }
        }
        .onChange(of: filter) { visibleTagCount = Self.tagPageSize }
        .onChange(of: tagsExpanded) {
            if !tagsExpanded { visibleTagCount = Self.tagPageSize }
        }
        .alert("Remote branch is gone", isPresented: Binding(
            get: { branchWithMissingUpstream != nil },
            set: { if !$0 { branchWithMissingUpstream = nil } }
        ), presenting: branchWithMissingUpstream) { _ in
            Button("OK") {}
        } message: { branch in
            if let upstream = branch.upstream {
                Text("“\(upstream)” no longer exists on the remote. Your local branch “\(branch.name)” is still available.")
            }
        }
    }

    private func selectedLocalBranches(in items: Set<GitSidebarItem>) -> [GitLocalBranch] {
        let branches = store.snapshot.localBranches.filter { items.contains(.branch($0.name)) }
        return branches.count == items.count ? branches : []
    }

    @ViewBuilder private func menu(for item: GitSidebarItem?) -> some View {
        switch item {
        case .branch(let name):
            if let branch = store.snapshot.localBranches.first(where: { $0.name == name }) {
                GitLocalBranchContextMenu(branch: branch, store: store)
            }
        case .remoteBranch(let name):
            if let branch = store.snapshot.remoteBranches.first(where: { $0.refName == name }) {
                GitRemoteBranchContextMenu(branch: branch, store: store)
            }
        case .tag(let name):
            if let tag = store.snapshot.tags.first(where: { $0.name == name }) {
                GitTagContextMenu(tag: tag, store: store)
            }
        case .worktree(let path):
            if let worktree = store.snapshot.worktrees.first(where: { $0.id == path }) {
                Button("Open Worktree in New Tab") { openWorktree(worktree) }
                    .disabled(!store.canOpenWorktree(worktree))
                Button("Delete Worktree…", role: .destructive) { store.presentDeleteWorktree(worktree) }
                    .disabled(!worktree.canRemove(from: store.root))
            }
        case .stash(let selector):
            if let stash = store.snapshot.stashes.first(where: { $0.selector == selector }) {
                GitStashContextMenu(stash: stash, store: store)
            }
        default:
            EmptyView()
        }
    }
}

private struct GitRefGroupHeader<Action: View>: View {
    let title: LocalizedStringResource
    @Binding var isExpanded: Bool
    @ViewBuilder let action: () -> Action

    init(_ title: LocalizedStringResource, isExpanded: Binding<Bool>, @ViewBuilder action: @escaping () -> Action) {
        self.title = title
        _isExpanded = isExpanded
        self.action = action
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 10)
                        .accessibilityHidden(true)
                    Text(title)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
            action()
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
        .buttonStyle(.borderless)
    }
}

struct GitTagRow: View {
    let tag: GitTag

    var body: some View {
        Label(tag.name, systemImage: "tag")
            .lineLimit(1)
            .truncationMode(.middle)
            .help(tag.name)
    }
}

struct GitBranchRow: View {
    let branch: GitLocalBranch
    let onShowUpstreamWarning: (GitLocalBranch) -> Void
    /// Set on the current branch when it is pushed but has no pull request.
    var pullRequestSuggestion: GitPullRequestTarget?
    var onCreatePullRequest: (GitPullRequestTarget) -> Void = { _ in }

    private var missingUpstream: String? { branch.isRemoteUpstreamGone ? branch.upstream : nil }

    var body: some View {
        Label {
            HStack(spacing: 4) {
                if let upstream = missingUpstream {
                    Button {
                        onShowUpstreamWarning(branch)
                    } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ClaudeTheme.statusWarning)
                    }
                    .buttonStyle(.borderless)
                    .help("The remote branch “\(upstream)” is gone.")
                    .accessibilityLabel("Remote branch “\(upstream)” is gone")
                    .accessibilityIdentifier("git-missing-upstream-\(branch.name)")
                }
                Text(branch.name)
                    .fontWeight(branch.isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let pullRequestSuggestion {
                    GitSidebarPullRequestButton(target: pullRequestSuggestion) {
                        onCreatePullRequest(pullRequestSuggestion)
                    }
                }
                if branch.ahead > 0 {
                    Text("\(branch.ahead)↑").monospacedDigit().fixedSize()
                }
                if branch.behind > 0 {
                    Text("\(branch.behind)↓").monospacedDigit().fixedSize()
                }
            }
            .font(.system(size: ClaudeTheme.size(12)))
        } icon: {
            if branch.isCurrent {
                Image(systemName: "checkmark.circle.fill").themedAccentInk()
            } else {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
            }
        }
        .help(missingUpstream.map { String(localized: "The remote branch “\($0)” is gone.") }
              ?? branch.upstream.map { String(localized: "\(branch.name) tracks \($0)") } ?? branch.name)
        .accessibilityLabel(branch.isCurrent ? String(localized: "\(branch.name), current branch") : branch.name)
        .accessibilityValue(missingUpstream.map { Text("Remote branch “\($0)” is gone") }
                            ?? (branch.upstream == nil ? Text("No upstream") : Text("\(branch.ahead) ahead, \(branch.behind) behind")))
        .accessibilityIdentifier("git-branch-\(branch.name)")
    }
}
