import AppKit
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Opens the full Git workflow window for a checkout.
struct GitWindowValue: Codable, Hashable {
    let path: String
    var workspaceID: String?
    var projectID: UUID?
}

/// Joins a newly opened Git window to the frontmost Git group, including when
/// the open request came from a workspace window in another tab group.
struct GitWindowTabAccessor: NSViewRepresentable {
    final class AttachmentView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.tabbingIdentifier != "rxcode.git" else { return }
            window.tabbingIdentifier = "rxcode.git"
            window.tabbingMode = .preferred

            let sibling = NSApp.orderedWindows.first {
                $0 !== window && $0.tabbingIdentifier == window.tabbingIdentifier
            }
            if let sibling, sibling.tabbedWindows?.contains(window) != true {
                sibling.addTabbedWindow(window, ordered: .above)
            }
        }
    }

    func makeNSView(context: Context) -> AttachmentView { AttachmentView() }
    func updateNSView(_ view: AttachmentView, context: Context) {}
}

struct GitNewTabView: View {
    @Environment(AppState.self) private var appState
    let select: (Project) -> Void

    var body: some View {
        let projects = appState.projects.filter { !$0.isGlobalChat && !$0.path.isEmpty }
        Group {
            if projects.isEmpty {
                ContentUnavailableView("No projects", systemImage: "folder")
            } else {
                Menu("Choose Project") {
                    ForEach(projects) { project in
                        Button(project.name) { select(project) }
                    }
                }
                .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minWidth: 900, minHeight: 560)
        .navigationTitle("Git")
    }
}

struct GitWindowRoot: View {
    let workspaceManager: WorkspaceManager
    @Binding var value: GitWindowValue
    @State private var openingCheckout: GitWindowValue
    @State private var windowState = WindowState()

    init(workspaceManager: WorkspaceManager, value: Binding<GitWindowValue>) {
        self.workspaceManager = workspaceManager
        _value = value
        _openingCheckout = State(initialValue: value.wrappedValue)
    }

    var body: some View {
        let workspaceID = value.workspaceID ?? workspaceManager.frontmostWorkspaceID
        let projectPicker = GitProjectPicker(checkout: $value, openingCheckout: openingCheckout)
        GitCheckoutView(path: value.path, projectPicker: projectPicker)
            .id(value.path)
            .environment(workspaceManager.appState(for: workspaceID))
            .environment(windowState)
            .frame(minWidth: 900, minHeight: 560)
    }
}

private struct GitCheckoutView: View {
    let path: String
    let projectPicker: GitProjectPicker
    @State private var repository = RepositoryStatus(includeFileTrees: true)

    var body: some View {
        Group {
            if case .ready(let tree) = repository.state {
                GitWorkflowView(root: tree.root, projectPicker: projectPicker)
                    .id(tree.root)
            } else {
                Group {
                    if case .unavailable(let reason) = repository.state {
                        RepositoryUnavailableView(path: path, reason: reason)
                    } else if repository.state == .notRepository {
                        ContentUnavailableView("No Git repository", systemImage: "arrow.triangle.branch",
                                               description: Text(path))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(URL(fileURLWithPath: path).lastPathComponent)
                .toolbar(removing: .title)
                .toolbar { projectPicker }
            }
        }
        .environment(repository)
        .task(id: path) { await repository.observe(path) }
    }
}

private struct GitProjectPicker: ToolbarContent {
    @Binding var checkout: GitWindowValue
    let openingCheckout: GitWindowValue
    var branch = ""
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            picker
                .toolbarTitleWidth()
        }
        if !branch.isEmpty {
            ToolbarItem(placement: .navigation) {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
                    .toolbarTitleWidth()
                    .padding(.horizontal, 4)
                    .help(branch)
                    .accessibilityIdentifier("git-current-branch")
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    private var picker: some View {
        let projects = appState.projects.filter { !$0.isGlobalChat && !$0.path.isEmpty }
        let workspaceID = appState.activeWorkspace.id
        let original = GitWindowValue(path: openingCheckout.path, workspaceID: workspaceID, projectID: openingCheckout.projectID)
        let current = GitWindowValue(path: checkout.path, workspaceID: workspaceID, projectID: checkout.projectID)
        var options = projects.map { GitWindowValue(path: $0.path, workspaceID: workspaceID, projectID: $0.id) }
        let selected = options.first {
            $0.path == current.path && (current.projectID == nil || $0.projectID == current.projectID)
        } ?? current
        if !options.contains(where: { $0.path == original.path }) {
            options.append(original)
        }
        if !options.contains(selected) {
            options.append(selected)
        }

        let selectedTitle = title(for: selected, projects: projects)
        return Menu {
            Picker("Project", selection: Binding(get: { selected }, set: { checkout = $0 })) {
                ForEach(options, id: \.self) { option in
                    Text(title(for: option, projects: projects)).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Divider()
            Menu("Open Project in New Tab") {
                ForEach(options, id: \.self) { option in
                    Button(title(for: option, projects: projects)) {
                        openWindow(id: "git-window", value: option)
                    }
                }
            }
        } label: {
            Text(selectedTitle)
                .truncationMode(.middle)
        }
        .help(selectedTitle)
        .accessibilityLabel("Project")
        .accessibilityValue(selectedTitle)
        .accessibilityIdentifier("git-project-picker")
    }

    private func title(for checkout: GitWindowValue, projects: [Project]) -> String {
        guard let project = projects.first(where: { $0.id == checkout.projectID && $0.path == checkout.path }) else {
            return URL(fileURLWithPath: checkout.path).lastPathComponent
        }
        guard projects.contains(where: { $0.id != project.id && $0.name == project.name }) else {
            return project.name
        }
        return "\(project.name) (\((project.path as NSString).abbreviatingWithTildeInPath))"
    }
}

private struct GitWorkflowView: View {
    private struct PullRequestLookup: Equatable {
        let checkout: GitHubCheckout
        let accountID: String
        let refreshCount: Int
    }

    @State private var store: GitWorkflowStore
    @State private var commitTab: GitCommitDetailTab = .changes
    @State private var pullRequestRefreshCount = 0
    @State private var showsPullRequestTip = false
    @Environment(RepositoryStatus.self) private var repository
    @Environment(AppState.self) private var appState
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow
    private let projectPicker: GitProjectPicker

    init(root: String, projectPicker: GitProjectPicker) {
        _store = State(initialValue: GitWorkflowStore(root: root))
        self.projectPicker = projectPicker
    }

    var body: some View {
        NavigationSplitView {
            GitWorkflowSidebar(store: store, openWorktree: showWorktree)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 340)
        } detail: {
            // Attach the toolbar to the detail column (as the main window does) so the
            // flexible spacer pushes the action items to the trailing edge.
            workspacePane
                .toolbar { toolbar }
        }
        .navigationSplitViewStyle(.balanced)
        .background { GitFileSelectAllMonitor(store: store) }
        .navigationTitle((store.root as NSString).lastPathComponent)
        .toolbar(removing: .title)
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.snapshot.pendingOperation != nil || store.snapshot.hasUnmergedFiles {
                GitPendingOperationBanner(store: store, fixConflicts: fixConflictsWithAgent)
            }
        }
        .disabled(store.operation != nil)
        .overlay { GitOperationOverlay(operation: store.operation) }
        .task { ExternalEditorService.shared.detectIfNeeded() }
        .task(id: store.selection) { await store.reloadHistory() }
        .onChange(of: repository.state) { Task { await store.reloadAfterStatusChange() } }
        .onChange(of: repository.unchangedRefreshRevision) { Task { await store.reloadWorktrees() } }
        .task { await store.reload() }
        .task(id: store.snapshot.remotes) { await store.fetchRemotesPeriodically() }
        .task(id: pullRequestLookup) {
            guard let lookup = pullRequestLookup, let branch = lookup.checkout.branch else {
                // Signed out or no branch: forget any earlier result so no stale prompt lingers.
                if let checkout = store.gitHubCheckout { store.setPullRequestPresence(nil, for: checkout) }
                return
            }
            let presence = await appState.lookUpBranchPullRequest(repository: lookup.checkout.repository, branch: branch)
            guard !Task.isCancelled, pullRequestLookup == lookup else { return }
            store.setPullRequestPresence(presence, for: lookup.checkout)
        }
        .onChange(of: store.pullRequestSuggestion, initial: true) { _, suggestion in
            showsPullRequestTip = suggestion.map { !GitPullRequestTipLedger.isDismissed($0) } ?? false
        }
        .sheet(item: $store.sheet) { sheet in sheetContent(sheet).appThemeForeground() }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(get: { store.confirmation != nil }, set: { if !$0 { store.confirmation = nil } }),
            titleVisibility: .visible,
            presenting: store.confirmation
        ) { confirmation in
            Button(confirmationButton(confirmation), role: .destructive) { confirm(confirmation) }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmationMessage(confirmation))
        }
        .sheet(isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            if let error = store.error {
                GitOperationFailureView(output: error, fixConflicts: conflictAction) { store.error = nil }
                    .appThemeForeground()
            }
        }
    }

    private var conflictAction: (() -> Void)? {
        guard store.snapshot.hasUnmergedFiles else { return nil }
        return { fixConflictsWithAgent() }
    }

    private func fixConflictsWithAgent() {
        let checkout = projectPicker.checkout
        store.sheet = nil
        store.error = nil
        store.perform("Starting agent…") {
            guard let project = appState.projects.first(where: { $0.id == checkout.projectID })
                    ?? appState.projects.first(where: { $0.path == checkout.path }) else {
                return String(localized: "The project for this checkout is no longer available.")
            }
            do {
                let threadID = try await store.startConflictResolution(for: project, using: appState)
                openWindow(id: "chat-window", value: ChatWindowValue(
                    instanceId: UUID(), workspaceID: appState.activeWorkspace.id, sessionId: threadID
                ))
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    private func showWorktree(_ worktree: GitWorktreeService.WorktreeInfo) {
        guard store.canOpenWorktree(worktree) else { return }
        let checkout = projectPicker.checkout
        openWindow(id: "git-window", value: GitWindowValue(
            path: worktree.id, workspaceID: checkout.workspaceID, projectID: checkout.projectID
        ))
    }

    // MARK: Workspace

    @ViewBuilder private var workspacePane: some View {
        switch store.selection {
        case .localChanges:
            GitLocalChangesView(store: store)
        case .worktree(let path):
            if let worktree = store.snapshot.worktrees.first(where: { $0.id == path }) {
                ContentUnavailableView {
                    Label(worktree.branch.isEmpty ? worktree.path.lastPathComponent : worktree.branch,
                          systemImage: "arrow.triangle.branch")
                } description: {
                    Text(worktree.path.path).textSelection(.enabled)
                } actions: {
                    Button("Open Worktree") { showWorktree(worktree) }
                        .disabled(!store.canOpenWorktree(worktree))
                    if worktree.canRemove(from: store.root) {
                        Button("Delete Worktree…", role: .destructive) { store.presentDeleteWorktree(worktree) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .stash(let selector):
            if let stash = store.snapshot.stashes.first(where: { $0.selector == selector }) {
                HSplitView {
                    GitStashSummaryView(stash: stash, store: store)
                        .frame(minWidth: 240, idealWidth: 300, maxHeight: .infinity)
                    GitStashDiffView(stash: stash, root: store.root)
                        .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView("Stash not found", systemImage: "archivebox")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        default:
            GeometryReader { geometry in
                let minimumCommitHeight: CGFloat = 200
                let measuredHeight = geometry.size.height
                // The split view can receive an unbounded or undersized height during measurement.
                let height = measuredHeight.isFinite ? max(minimumCommitHeight, measuredHeight) : minimumCommitHeight
                let historyHeight = min(300, height * 0.4, height - minimumCommitHeight)
                VSplitView {
                    GitHistoryGraphView(store: store)
                        .frame(minHeight: historyHeight, maxHeight: .infinity)
                    commitPane
                        .frame(minHeight: minimumCommitHeight, idealHeight: height - historyHeight, maxHeight: .infinity)
                        .layoutPriority(1)
                }
            }
        }
    }

    @ViewBuilder private var commitPane: some View {
        if let commit = store.selectedCommit {
            GitCommitDetailView(commit: commit, store: store, tab: $commitTab)
        } else {
            ContentUnavailableView("Select a commit", systemImage: "point.3.connected.trianglepath.dotted")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        projectToolbar
        ToolbarSpacer(.flexible, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            Button("Fetch", systemImage: "arrow.triangle.2.circlepath") {
                store.perform("Fetching…") { await store.fetchRemotes() }
            }
            .help("Fetch all remotes")
            .disabled(store.snapshot.remotes.isEmpty)
        }

        ToolbarItem(placement: .primaryAction) {
            ControlGroup {
                Button("Pull…", systemImage: "arrow.down.circle") {
                    store.sheet = .pull
                }
                .help(pullHelp)
                .disabled(store.currentBranch == nil)

                Button("Push…", systemImage: "arrow.up.circle") {
                    if let branch = store.currentBranch {
                        store.sheet = .push(.branch(branch))
                    }
                }
                .help("Choose a remote and push options")
                .disabled(store.currentBranch == nil)
            } label: {
                Label("Pull and Push", systemImage: "arrow.up.arrow.down")
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button("Stash", systemImage: "archivebox") { store.sheet = .stash }
                .help("Stash uncommitted changes")
            Button("New Branch", systemImage: "plus") {
                store.presentCreateBranchFromHead()
            }
            .help("Create a branch from HEAD")
            .disabled(store.snapshot.headCommit == nil)
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task {
                    if let path = repository.path { await repository.refresh(at: path) }
                    await store.reload()
                    pullRequestRefreshCount += 1
                }
            }
            .help("Reload the repository")
        }

        if let suggestion = store.pullRequestSuggestion {
            ToolbarItem(placement: .primaryAction) {
                Button("Create PR", systemImage: "arrow.triangle.pull") {
                    presentCreatePullRequest(suggestion)
                }
                .help("\(suggestion.branch) is pushed but has no pull request. Create one with an agent-drafted title and description.")
                .accessibilityIdentifier("git-create-pr-toolbar")
                .popover(isPresented: $showsPullRequestTip, arrowEdge: .bottom) {
                    GitPullRequestTipView(branch: suggestion.branch) {
                        showsPullRequestTip = false
                        presentCreatePullRequest(suggestion)
                    } onDismiss: {
                        GitPullRequestTipLedger.dismiss(suggestion)
                        showsPullRequestTip = false
                    }
                }
            }
        }

        if let checkout = store.gitHubCheckout, let url = gitHubWebURL(forOwnerRepo: checkout.repository) {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Open in GitHub", systemImage: "globe") { openURL(url) }
                    if let pullRequestURL {
                        Button("Open Pull Request", systemImage: "arrow.triangle.pull") { openURL(pullRequestURL) }
                    }
                } label: {
                    Label {
                        Text("GitHub")
                    } icon: {
                        Image(.gitHubMark)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                    }
                }
                .menuIndicator(.visible)
                .help("GitHub")
            }
        }
    }

    private var projectToolbar: GitProjectPicker {
        var picker = projectPicker
        picker.branch = store.snapshot.currentBranch
            ?? store.snapshot.headCommit.map { String(localized: "Detached at \(String($0.prefix(7)))") }
            ?? ""
        return picker
    }

    private var pullHelp: String {
        guard let branch = store.currentBranch, let upstream = branch.upstream else {
            return String(localized: "The current branch has no upstream")
        }
        return branch.behind > 0 ? String(localized: "Pull \(branch.behind) commits from \(upstream)") : String(localized: "Pull from \(upstream)")
    }

    private var pullRequestLookup: PullRequestLookup? {
        guard let checkout = store.gitHubCheckout, checkout.branch != nil,
              appState.isSignedIn, let accountID = appState.rxUser?.id else { return nil }
        return PullRequestLookup(checkout: checkout, accountID: accountID, refreshCount: pullRequestRefreshCount)
    }

    private var pullRequestURL: URL? {
        guard let checkout = store.gitHubCheckout, let branch = checkout.branch else { return nil }
        if let pullRequest = appState.pullRequest(forRepository: checkout.repository, branch: branch) {
            return pullRequest.url
        }
        guard case .exists(let url) = store.pullRequestPresence else { return nil }
        return url
    }

    private func presentCreatePullRequest(_ target: GitPullRequestTarget) {
        // Opening the flow counts as acting on the tip.
        GitPullRequestTipLedger.dismiss(target)
        showsPullRequestTip = false
        store.sheet = .createPullRequest(target)
    }

    // MARK: Sheets

    @ViewBuilder private func sheetContent(_ sheet: GitSheet) -> some View {
        switch sheet {
        case .commit(let amend):
            if case .ready(let tree) = repository.state {
                GitWindowCommitSheet(tree: tree, amend: amend)
            }
        case .pull:
            GitPullSheet(store: store, fixConflicts: fixConflictsWithAgent)
        case .push(.branch(let branch)):
            GitPushSheet(store: store, initialBranch: branch)
        case .push(.tag(let tag)):
            GitPushTagSheet(store: store, tag: tag)
        case .createBranch(let start, let label):
            let checkout = projectPicker.checkout
            let project = appState.projects.first { $0.id == checkout.projectID }
                ?? appState.projects.first { $0.path == checkout.path || $0.path == store.root }
            GitCreateBranchSheet(store: store, startPoint: start, label: label, project: project)
        case .renameBranch(let name):
            GitRenameBranchSheet(store: store, branch: name)
        case .deleteBranches(let branches, let remotes):
            GitDeleteBranchesSheet(store: store, branches: branches, remotes: remotes)
        case .addWorktree(let branch):
            GitAddWorktreeSheet(store: store, initialBranch: branch)
        case .deleteWorktree(let worktree, let branch):
            GitDeleteWorktreeSheet(store: store, worktree: worktree, branch: branch)
        case .createTag(let target, let label):
            GitCreateTagSheet(store: store, target: target, label: label)
        case .reword(let commit):
            GitRewordSheet(store: store, commit: commit)
        case .interactiveRebase(let base, let steps):
            GitInteractiveRebaseSheet(store: store, base: base, steps: steps, fixConflicts: fixConflictsWithAgent)
        case .stash:
            GitStashSheet(store: store)
        case .editGitIgnore(let patterns):
            GitIgnoreSheet(root: store.root, patterns: patterns, repository: repository)
        case .addRemote:
            GitAddRemoteSheet(store: store)
        case .searchTags:
            GitTagSearchSheet(store: store)
        case .createPullRequest(let target):
            GitCreatePullRequestSheet(store: store, target: target)
        }
    }

    // MARK: Confirmations

    private var confirmationTitle: String {
        guard let confirmation = store.confirmation else { return "" }
        switch confirmation {
        case .reset(_, let mode):
            return String(localized: "Reset \(store.snapshot.currentBranch ?? "HEAD") (\(mode.rawValue))?")
        case .deleteRemoteBranch(let branch): return String(localized: "Delete “\(branch.refName)” from the remote?")
        case .deleteTag(let name): return String(localized: "Delete tag “\(name)”?")
        case .dropStash(let stash): return String(localized: "Drop \(stash.selector)?")
        case .discard(let files): return String(localized: "Discard changes in \(files.count) files?")
        case .removeRemote(let name): return String(localized: "Remove remote “\(name)”?")
        }
    }

    private func confirmationButton(_ confirmation: GitConfirmation) -> String {
        switch confirmation {
        case .reset: String(localized: "Reset")
        case .deleteRemoteBranch, .deleteTag: String(localized: "Delete")
        case .dropStash: String(localized: "Drop")
        case .discard: String(localized: "Discard")
        case .removeRemote: String(localized: "Remove")
        }
    }

    private func confirmationMessage(_ confirmation: GitConfirmation) -> String {
        switch confirmation {
        case .reset(let commit, let mode):
            let target = "\(commit.shortID) \(commit.subject)"
            return switch mode {
            case .soft: String(localized: "Moves the branch to \(target). Later commits’ changes stay staged.")
            case .mixed: String(localized: "Moves the branch to \(target). Later commits’ changes stay in the working tree, unstaged.")
            case .hard: String(localized: "Moves the branch to \(target) and permanently discards later commits and all uncommitted changes.")
            }
        case .deleteRemoteBranch: return String(localized: "Removes the branch for everyone using this remote.")
        case .deleteTag: return String(localized: "Only the local tag is deleted.")
        case .dropStash(let stash): return stash.message
        case .discard(let files): return files.prefix(8).map(\.displayPath).joined(separator: "\n") + String(localized: "\nThis can’t be undone.")
        case .removeRemote: return String(localized: "Remote-tracking branches for this remote are removed.")
        }
    }

    private func confirm(_ confirmation: GitConfirmation) {
        let root = store.root
        switch confirmation {
        case .reset(let commit, let mode):
            store.perform("Resetting…") { await GitWorkflow.reset(to: commit.id, mode: mode, at: root) }
        case .deleteRemoteBranch(let branch):
            store.perform("Deleting remote branch…") { await GitWorkflow.deleteRemoteBranch(branch, at: root) }
        case .deleteTag(let name):
            store.perform("Deleting tag…") { await GitWorkflow.deleteTag(name, at: root) }
            if store.selection == .tag(name) { store.selection = .allCommits }
        case .dropStash(let stash):
            store.perform("Dropping stash…") { await GitWorkflow.dropStash(stash, at: root) }
            if store.selection == .stash(stash.selector) { store.selection = .allCommits }
        case .discard(let files):
            let untracked = files.filter { $0.diffMode == .untracked }.flatMap(\.pathspecs)
            let tracked = files.filter { $0.diffMode == .unstaged }.flatMap(\.pathspecs)
            store.perform("Discarding changes…") {
                if let failure = await GitWorkflow.discard(paths: tracked, untracked: false, at: root) { return failure }
                return await GitWorkflow.discard(paths: untracked, untracked: true, at: root)
            }
        case .removeRemote(let name):
            store.perform("Removing remote…") { await GitWorkflow.removeRemote(name, at: root) }
        }
    }
}

/// Owns the commit message for this Git window.
private struct GitWindowCommitSheet: View {
    let tree: GitWorkingTree
    let amend: GitAmendDraft?
    @State private var message: String

    init(tree: GitWorkingTree, amend: GitAmendDraft?) {
        self.tree = tree
        self.amend = amend
        _message = State(initialValue: amend?.message ?? "")
    }

    var body: some View {
        GitCommitSheet(tree: tree, message: $message, amend: amend)
    }
}

/// Intercept Select All before AppKit applies it to the sidebar or history list.
private struct GitFileSelectAllMonitor: NSViewRepresentable {
    let store: GitWorkflowStore

    func makeNSView(context: Context) -> MonitorView {
        MonitorView(store: store)
    }

    func updateNSView(_ view: MonitorView, context: Context) {}

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class MonitorView: NSView {
        private let store: GitWorkflowStore
        private var monitor: Any?

        init(store: GitWorkflowStore) {
            self.store = store
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, window.attachedSheet == nil,
                      event.charactersIgnoringModifiers?.lowercased() == "a",
                      event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return event }
                if let editor = window.firstResponder as? NSTextView, editor.isEditable { return event }
                guard store.operation == nil else { return nil }
                let staged = store.selection == .localChanges && isStagedListFocused(in: window)
                if store.selection != .localChanges { store.selection = .localChanges }
                store.selectAllFilesInStagedPane = staged
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func isStagedListFocused(in window: NSWindow) -> Bool {
            guard let anchor = store.stagedFileList, anchor.window === window,
                  let responder = window.firstResponder as? NSView else { return false }
            // The table may be scrolled, so use its viewport to identify its pane.
            let focus = responder.enclosingScrollView ?? responder
            let area = anchor.convert(anchor.bounds, to: nil).insetBy(dx: -2, dy: -2)
            let focusedArea = focus.convert(focus.visibleRect, to: nil)
            // In a split view SwiftUI's scroll view can extend underneath the
            // sidebar. Its trailing edge still lines up with the file pane.
            let trailingPoint = CGPoint(x: focusedArea.maxX - 1, y: focusedArea.midY)
            return !focusedArea.isEmpty && area.contains(trailingPoint) && focusedArea.height <= area.height
        }
    }
}

struct GitStagedFileListAnchor: NSViewRepresentable {
    let store: GitWorkflowStore

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        store.stagedFileList = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
