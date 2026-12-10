import RxCodeCore
import SwiftUI

struct GitOperationFailureView: View {
    let store: GitWorkflowStore
    var title: LocalizedStringResource = "Git operation failed"
    let failure: GitOperationFailure
    let close: () -> Void
    @State private var showingRepair = false

    var body: some View {
        if showingRepair {
            GitRepairSheet(store: store, failure: failure, back: { showingRepair = false }, close: close)
        } else {
            details
        }
    }

    private var details: some View {
        NavigationStack {
            ScrollView {
                Text(verbatim: failure.output)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(Text(title))
            .toolbar {
                ToolbarItem {
                    Button("Fix with Agent") { showingRepair = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK", action: close)
                }
            }
        }
        .frame(minWidth: 400, idealWidth: 540, maxWidth: 680, minHeight: 200, idealHeight: 320, maxHeight: 420)
    }
}

/// Runs a sheet action, keeps the sheet open on failure, and refreshes the Git window.
struct GitSheetOperation<Content: View>: View {
    let store: GitWorkflowStore
    let progressTitle: LocalizedStringResource
    let action: () async -> String?
    var conflictTitle: LocalizedStringResource?
    @ViewBuilder let content: (_ submit: @escaping () -> Void) -> Content
    @Environment(\.dismiss) private var dismiss
    @State private var running = false
    @State private var error: String?

    var body: some View {
        if let error {
            let title = store.snapshot.hasUnmergedFiles ? conflictTitle : nil
            GitOperationFailureView(
                store: store, title: title ?? "Git operation failed",
                failure: GitOperationFailure(output: error, operation: progressTitle)
            ) {
                if title != nil { dismiss() } else { self.error = nil }
            }
        } else {
            content(run)
                .disabled(running)
                .interactiveDismissDisabled(running)
                .overlay { GitOperationOverlay(operation: running ? progressTitle : nil) }
        }
    }

    private func run() {
        guard !running else { return }
        running = true
        Task {
            let failure = await action()
            await store.reload()
            running = false
            if let failure {
                error = failure
            } else {
                dismiss()
            }
        }
    }
}

private struct GitFormSheet<Content: View>: View {
    let title: LocalizedStringResource
    let confirmTitle: LocalizedStringResource
    let progressTitle: LocalizedStringResource
    let canConfirm: Bool
    var confirmRole: ButtonRole? = nil
    let store: GitWorkflowStore
    let action: () async -> String?
    var conflictTitle: LocalizedStringResource?
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        GitSheetOperation(store: store, progressTitle: progressTitle, action: action, conflictTitle: conflictTitle) { submit in
            NavigationStack {
                Form { content() }
                    .formStyle(.grouped)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(Text(title))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { dismiss() }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(String(localized: confirmTitle), role: confirmRole, action: submit)
                                .disabled(!canConfirm)
                        }
                    }
            }
            .frame(minWidth: 460, idealWidth: 520, maxWidth: .infinity, minHeight: 320, idealHeight: 380, maxHeight: .infinity)
        }
    }
}

struct GitPullSheet: View {
    let store: GitWorkflowStore
    @State private var strategy: GitWorkflow.PullStrategy = .fastForwardOnly

    var body: some View {
        let branch = store.currentBranch
        GitFormSheet(
            title: "Pull Branch",
            confirmTitle: "Pull",
            progressTitle: "Pulling…",
            canConfirm: branch?.upstream != nil,
            store: store,
            action: { await GitWorkflow.pull(strategy, at: store.root) },
            conflictTitle: "Pull stopped with conflicts"
        ) {
            if let branch {
                LabeledContent("Branch", value: branch.name)
                if let upstream = branch.upstream {
                    LabeledContent("Upstream", value: upstream)
                } else {
                    LabeledContent("Upstream") {
                        Button("Create Remote…") { store.sheet = .push(.branch(branch)) }
                    }
                }
            }
            Picker("Strategy", selection: $strategy) {
                Text("Fast-forward Only").tag(GitWorkflow.PullStrategy.fastForwardOnly)
                Text("Merge").tag(GitWorkflow.PullStrategy.merge)
                Text("Rebase").tag(GitWorkflow.PullStrategy.rebase)
            }
            .pickerStyle(.radioGroup)
            .foregroundStyle(ClaudeTheme.textPrimary, ClaudeTheme.textSecondary, ClaudeTheme.textTertiary)
            .disabled(branch?.upstream == nil)
        }
    }
}

struct GitPushTagSheet: View {
    let store: GitWorkflowStore
    let tag: GitTag
    @State private var remote: String?

    init(store: GitWorkflowStore, tag: GitTag) {
        self.store = store
        self.tag = tag
        _remote = State(initialValue: store.defaultRemote)
    }

    var body: some View {
        GitFormSheet(
            title: "Push Tag",
            confirmTitle: "Push",
            progressTitle: "Pushing…",
            canConfirm: remote.map(store.snapshot.remotes.contains) == true,
            store: store,
            action: {
                guard let remote else { return String(localized: "Select a remote before pushing.") }
                return await GitWorkflow.pushTag(tag.name, remote: remote, at: store.root)
            }
        ) {
            LabeledContent("Tag", value: tag.name)
            Picker("Remote", selection: $remote) {
                if remote == nil { Text("Select a remote").tag(nil as String?) }
                ForEach(store.snapshot.remotes, id: \.self) { Text($0).tag(Optional($0)) }
            }
        }
    }
}

private func isValidRefName(_ name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, trimmed == name, !name.hasPrefix("-"), !name.hasSuffix("/"), !name.hasSuffix(".lock") else { return false }
    let forbidden = CharacterSet(charactersIn: " ~^:?*[\\").union(.controlCharacters)
    return name.rangeOfCharacter(from: forbidden) == nil && !name.contains("..") && !name.contains("@{")
}

struct GitCreateBranchSheet: View {
    let store: GitWorkflowStore
    let startPoint: String
    let label: String
    let project: Project?
    @Environment(AppState.self) private var appState
    @State private var name = ""
    @State private var checkout = true
    @State private var generating = false
    @State private var suggestionError: String?

    var body: some View {
        @Bindable var appState = appState
        let sections = appState.codingModelSections
        let key = appState.branchNameModelKey
        let model = sections.lazy.flatMap(\.models).first { $0.key == key }
        let unavailable = !key.isEmpty && model == nil
        GitFormSheet(
            title: "New Branch",
            confirmTitle: "Create Branch",
            progressTitle: "Creating branch…",
            canConfirm: isValidRefName(name),
            store: store,
            action: {
                if let failure = await GitWorkflow.createBranch(name, at: startPoint, checkout: checkout, root: store.root) {
                    return failure
                }
                if checkout { store.selection = .branch(name) }
                return nil
            }
        ) {
            LabeledContent("Starting point", value: label)
            TextField("Branch name", text: $name, prompt: Text("feature/my-change"))
            Toggle("Check out after creating", isOn: $checkout)
            Section {
                Picker("Branch name model", selection: $appState.branchNameModelKey) {
                    Text("Project Default").tag("")
                    if unavailable {
                        Text("Selected model unavailable").tag(key).disabled(true)
                    }
                    ForEach(sections) { section in
                        Section(section.title) {
                            ForEach(section.models, id: \.key) { model in
                                Text(verbatim: model.displayName).tag(model.key)
                            }
                        }
                    }
                }
                .pickerStyle(.menu)
                .menuOrder(.fixed)
                .accessibilityIdentifier("git-branch-name-model")
                Button("Generate with Agent", systemImage: "sparkles") { generateName(with: model) }
                    .disabled(unavailable)
            }
        }
        .disabled(generating)
        .interactiveDismissDisabled(generating)
        .overlay { GitOperationOverlay(operation: generating ? "Generating branch name…" : nil) }
        .alert("Branch name generation failed", isPresented: Binding(
            get: { suggestionError != nil }, set: { if !$0 { suggestionError = nil } }
        )) {
            Button("OK") { suggestionError = nil }
        } message: {
            Text(suggestionError ?? "")
        }
    }

    private func generateName(with model: AgentModel?) {
        guard !generating else { return }
        generating = true
        Task {
            defer { generating = false }
            do {
                name = try await appState.suggestGitBranchName(at: store.root, project: project, model: model)
            } catch {
                suggestionError = error.localizedDescription
            }
        }
    }
}

struct GitRenameBranchSheet: View {
    let store: GitWorkflowStore
    let branch: String
    @State private var name: String

    init(store: GitWorkflowStore, branch: String) {
        self.store = store
        self.branch = branch
        _name = State(initialValue: branch)
    }

    var body: some View {
        GitFormSheet(
            title: "Rename Branch",
            confirmTitle: "Rename",
            progressTitle: "Renaming branch…",
            canConfirm: isValidRefName(name) && name != branch,
            store: store,
            action: { await GitWorkflow.renameBranch(branch, to: name, at: store.root) }
        ) {
            LabeledContent("Current name", value: branch)
            TextField("New name", text: $name)
        }
    }
}

struct GitDeleteBranchesSheet: View {
    let store: GitWorkflowStore
    let branches: [GitLocalBranch]
    let remotes: [GitRemoteBranch]
    @State private var excludedRemotes = Set<String>()
    @State private var selectedWorktrees = Set<GitWorktreeService.WorktreeInfo>()

    var body: some View {
        // A retry uses the originally reviewed tips and omits deletions that already succeeded.
        let localNames = Set(store.snapshot.localBranches.map(\.name))
        let remaining = branches.filter { localNames.contains($0.name) }
        let remoteIDs = Set(remaining.flatMap(store.snapshot.remoteBranches(for:)).map(\.id))
        let targets = remotes.filter { remoteIDs.contains($0.id) }
        let selectedRemotes = targets.filter { !excludedRemotes.contains($0.id) }
        let remainingNames = Set(remaining.map(\.name))
        let linked = store.snapshot.worktrees.filter { remainingNames.contains($0.branch) }
        GitFormSheet(
            title: branches.count == 1 ? "Delete Branch" : "Delete Branches",
            confirmTitle: "Delete",
            progressTitle: branches.count == 1 ? "Deleting branch…" : "Deleting branches…",
            canConfirm: remaining.contains { $0.name != store.snapshot.currentBranch },
            confirmRole: .destructive,
            store: store,
            action: {
                await GitWorkflow.deleteBranches(
                    remaining, alsoDelete: selectedRemotes, worktrees: linked.filter(selectedWorktrees.contains), at: store.root
                )
            }
        ) {
            Section {
                ForEach(remaining) { branch in
                    Label(branch.name, systemImage: "arrow.triangle.branch")
                }
            } header: {
                Text(remaining.count == 1 ? "Local branch" : "Local branches")
            } footer: {
                Text("Deleting a local branch can discard unmerged commits.")
            }
            if !linked.isEmpty {
                Section("Worktrees") {
                    ForEach(linked) { worktree in
                        if worktree.canRemove(from: store.root) {
                            Toggle(isOn: Binding(
                                get: { selectedWorktrees.contains(worktree) },
                                set: { if $0 { selectedWorktrees.insert(worktree) } else { selectedWorktrees.remove(worktree) } }
                            )) {
                                LabeledContent("Also delete worktree for \(worktree.branch)", value: worktree.path.path)
                            }
                        } else {
                            LabeledContent("Worktree for \(worktree.branch)", value: worktree.path.path)
                            Text("This checkout protects its branch from deletion.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
            Section {
                if targets.isEmpty {
                    Toggle("Also delete corresponding remote branches", isOn: .constant(false))
                        .disabled(true)
                }
                ForEach(targets) { target in
                    Toggle("Also delete “\(target.refName)” from the remote", isOn: Binding(
                        get: { !excludedRemotes.contains(target.id) },
                        set: { included in
                            if included { excludedRemotes.remove(target.id) }
                            else { excludedRemotes.insert(target.id) }
                        }
                    ))
                }
            } footer: {
                if !targets.isEmpty { Text("Deleting a remote branch removes it for everyone using that remote.") }
            }
            .toggleStyle(.checkbox)
        }
    }
}

struct GitAddWorktreeSheet: View {
    let store: GitWorkflowStore
    let initialBranch: String?
    @State private var newBranch = ""
    @State private var path = ""

    private var branch: String { initialBranch ?? newBranch }

    var body: some View {
        let destination = (path as NSString).expandingTildeInPath
        GitFormSheet(
            title: "Add Worktree",
            confirmTitle: "Add Worktree",
            progressTitle: "Adding worktree…",
            canConfirm: isValidRefName(branch) && destination.hasPrefix("/"),
            store: store,
            action: {
                await GitWorktreeService.shared.addWorktree(
                    for: branch, createBranch: initialBranch == nil, at: URL(fileURLWithPath: destination), from: store.root
                )
            }
        ) {
            if let initialBranch {
                LabeledContent("Branch", value: initialBranch)
            } else {
                LabeledContent("Starting point", value: store.headTargetLabel)
                TextField("New branch", text: $newBranch, prompt: Text("feature/my-change"))
            }
            TextField("Worktree path", text: $path, prompt: Text("~/Projects/my-worktree"))
        }
    }
}

struct GitDeleteWorktreeSheet: View {
    let store: GitWorkflowStore
    let worktree: GitWorktreeService.WorktreeInfo
    let branch: GitLocalBranch?
    @State private var deleteBranch = false

    var body: some View {
        GitFormSheet(
            title: "Delete Worktree",
            confirmTitle: "Delete",
            progressTitle: "Deleting worktree…",
            canConfirm: store.snapshot.worktrees.contains(worktree) && worktree.canRemove(from: store.root),
            confirmRole: .destructive,
            store: store,
            action: {
                await GitWorkflow.deleteWorktree(worktree, alsoDelete: deleteBranch ? branch : nil, at: store.root)
            }
        ) {
            LabeledContent("Worktree", value: worktree.path.path)
            if let branch {
                Section {
                    Toggle("Also delete local branch “\(branch.name)”", isOn: $deleteBranch)
                        .toggleStyle(.checkbox)
                } footer: {
                    Text("Deleting a local branch can discard unmerged commits.")
                }
            }
        }
    }
}

struct GitCreateTagSheet: View {
    let store: GitWorkflowStore
    let target: String
    let label: String
    @State private var name = ""
    @State private var message = ""

    var body: some View {
        GitFormSheet(
            title: "New Tag",
            confirmTitle: "Create Tag",
            progressTitle: "Creating tag…",
            canConfirm: isValidRefName(name),
            store: store,
            action: { await GitWorkflow.createTag(name, at: target, message: message, root: store.root) }
        ) {
            LabeledContent("Commit", value: label)
            TextField("Tag name", text: $name, prompt: Text("v1.0.0"))
            Section("Annotation (optional)") {
                TextEditor(text: $message)
                    .font(.body.monospaced())
                    .frame(minHeight: 80)
            }
        }
    }
}

struct GitTagSearchSheet: View {
    let store: GitWorkflowStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var results: [GitTag] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return search.isEmpty ? store.snapshot.tags : store.snapshot.tags.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        let tags = results
        NavigationStack {
            VStack(spacing: 0) {
                TextField("Search tags", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .padding(12)
                ClaudeThemeDivider()
                if tags.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(tags) { tag in
                        Button {
                            store.selection = .tag(tag.name)
                            dismiss()
                        } label: {
                            GitTagRow(tag: tag)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Search Tags")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .defaultFocus($searchFocused, true)
        }
        .frame(minWidth: 460, idealWidth: 520, maxWidth: .infinity, minHeight: 320, idealHeight: 480, maxHeight: .infinity)
    }
}

struct GitRewordSheet: View {
    let store: GitWorkflowStore
    let commit: GitCommit
    @State private var message: String

    init(store: GitWorkflowStore, commit: GitCommit) {
        self.store = store
        self.commit = commit
        _message = State(initialValue: commit.fullMessage)
    }

    var body: some View {
        GitFormSheet(
            title: "Reword Commit",
            confirmTitle: "Reword",
            progressTitle: "Rewording commit…",
            canConfirm: !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && message != commit.fullMessage,
            store: store,
            action: { await GitWorkflow.reword(commit, message: message, at: store.root) }
        ) {
            LabeledContent("Commit", value: commit.shortID)
            Section("Message") {
                TextEditor(text: $message)
                    .font(.body.monospaced())
                    .frame(minHeight: 160)
                    .accessibilityLabel("Commit message")
            }
            if commit.id != store.snapshot.headCommit {
                Text("Rewording an older commit rewrites every commit after it. Force push if the branch is already published.")
                    .font(.caption)
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
    }
}

struct GitStashSheet: View {
    let store: GitWorkflowStore
    @State private var message = ""
    @State private var includeUntracked = true

    var body: some View {
        GitFormSheet(
            title: "Stash Changes",
            confirmTitle: "Stash",
            progressTitle: "Stashing changes…",
            canConfirm: true,
            store: store,
            action: { await GitWorkflow.stash(message: message, includeUntracked: includeUntracked, at: store.root) }
        ) {
            TextField("Message", text: $message, prompt: Text("Optional description"))
            Toggle("Include untracked files", isOn: $includeUntracked)
        }
    }
}

struct GitAddRemoteSheet: View {
    let store: GitWorkflowStore
    let onAdded: (String) -> Void
    @State private var name: String
    @State private var url = ""
    @State private var added = false

    init(store: GitWorkflowStore, onAdded: @escaping (String) -> Void = { _ in }) {
        self.store = store
        self.onAdded = onAdded
        _name = State(initialValue: store.snapshot.remotes.isEmpty ? "origin" : "")
    }

    var body: some View {
        GitFormSheet(
            title: "Add Remote",
            confirmTitle: "Add Remote",
            progressTitle: "Adding remote…",
            canConfirm: isValidRefName(name) && !url.trimmingCharacters(in: .whitespaces).isEmpty,
            store: store,
            action: {
                if !added {
                    if let failure = await GitWorkflow.addRemote(name: name, url: url.trimmingCharacters(in: .whitespaces), at: store.root) {
                        return failure
                    }
                    added = true
                    onAdded(name)
                }
                return await GitHelper.runWithError(["fetch", "--", name], at: store.root)
            }
        ) {
            TextField("Name", text: $name, prompt: Text(store.snapshot.remotes.isEmpty ? "origin" : "upstream"))
                .disabled(added)
            TextField("URL", text: $url, prompt: Text("git@github.com:owner/repo.git"))
                .disabled(added)
        }
    }
}

// MARK: - Interactive Rebase

struct GitInteractiveRebaseSheet: View {
    let store: GitWorkflowStore
    let base: GitCommit
    @State private var steps: [GitRebaseStep]
    @State private var path: [String] = []
    @State private var running = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(store: GitWorkflowStore, base: GitCommit, steps: [GitRebaseStep]) {
        self.store = store
        self.base = base
        // Newest first, matching the history graph; the plan runs oldest first.
        _steps = State(initialValue: steps.reversed())
    }

    private var plan: [GitRebaseStep] { steps.reversed() }
    private var validation: GitRebasePlan.ValidationError? { GitRebasePlan.validate(plan) }

    var body: some View {
        if let error {
            GitOperationFailureView(
                store: store, title: "Rebase stopped",
                failure: GitOperationFailure(output: error, operation: "Interactive Rebase")
            ) { dismiss() }
        } else {
            rebaseForm
        }
    }

    private var rebaseForm: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                List {
                    Section {
                        ForEach($steps) { $step in
                            GitRebaseStepRow(step: $step)
                        }
                        .onMove { steps.move(fromOffsets: $0, toOffset: $1) }
                    } header: {
                        Text("Newest commit first. Drag to reorder.")
                    } footer: {
                        if let validation { Text(message(for: validation)).foregroundStyle(ClaudeTheme.statusError) }
                    }
                }
                .listStyle(.inset)
                ClaudeThemeDivider()
                HStack {
                    Text("Rebasing \(steps.count) commits onto \(base.parents.first.map { String($0.prefix(7)) } ?? String(localized: "the root"))")
                        .font(.caption)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Spacer()
                }
                .padding(10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Interactive Rebase")
            .navigationDestination(for: String.self) { id in
                if let index = steps.firstIndex(where: { $0.commit == id }) {
                    GitRebaseMessageEditor(step: $steps[index])
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start Rebase") { run() }
                        .disabled(validation != nil || running)
                }
            }
        }
        .frame(minWidth: 620, idealWidth: 700, maxWidth: .infinity, minHeight: 460, idealHeight: 560, maxHeight: .infinity)
        .disabled(running)
        .interactiveDismissDisabled(running)
        .overlay { GitOperationOverlay(operation: running ? "Rebasing…" : nil) }
    }

    private func message(for error: GitRebasePlan.ValidationError) -> String {
        switch error {
        case .empty: String(localized: "Keep at least one commit.")
        case .squashWithoutTarget: String(localized: "The oldest kept commit can’t be squashed or fixed up.")
        case .emptyRewordMessage: String(localized: "Reworded commits need a message.")
        }
    }

    private func run() {
        running = true
        let plan = plan
        Task {
            let failure = await GitWorkflow.interactiveRebase(plan, base: base.parents.first, at: store.root)
            await store.reload()
            running = false
            if let failure {
                // A paused rebase continues from the window's banner.
                error = failure
            } else {
                dismiss()
            }
        }
    }
}

private struct GitRebaseStepRow: View {
    @Binding var step: GitRebaseStep

    var body: some View {
        HStack(spacing: 10) {
            Picker("Action", selection: $step.action) {
                ForEach(GitRebaseStep.Action.allCases, id: \.self) { action in
                    Text(action.title).tag(action)
                }
            }
            .labelsHidden()
            .frame(width: 110)
            Text(String(step.commit.prefix(7)))
                .font(.system(size: ClaudeTheme.size(11), design: .monospaced))
                .foregroundStyle(ClaudeTheme.textTertiary)
            Text(step.action == .reword ? firstLine(step.message) : step.subject)
                .strikethrough(step.action == .drop)
                .foregroundStyle(step.action == .drop ? ClaudeTheme.textTertiary : ClaudeTheme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if step.action == .reword {
                NavigationLink(value: step.commit) {
                    Label("Edit Message", systemImage: "pencil")
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }

    private func firstLine(_ message: String) -> String {
        message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
    }
}

private struct GitRebaseMessageEditor: View {
    @Binding var step: GitRebaseStep

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Original: \(step.subject)")
                .font(.caption)
                .foregroundStyle(ClaudeTheme.textSecondary)
            TextEditor(text: $step.message)
                .font(.body.monospaced())
                .padding(4)
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(ClaudeTheme.borderSubtle) }
                .accessibilityLabel("Commit message")
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Edit Message")
    }
}

extension GitRebaseStep.Action {
    var title: LocalizedStringResource {
        switch self {
        case .pick: "Pick"
        case .reword: "Reword"
        case .squash: "Squash"
        case .fixup: "Fixup"
        case .drop: "Drop"
        }
    }
}
