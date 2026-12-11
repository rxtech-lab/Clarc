import SwiftUI
import RxCodeCore

// MARK: - BranchPickerChip

/// Shows the chat checkout and lets the user switch branches or create a worktree.
struct BranchPickerChip: View {
    enum Style {
        /// Filled chip for headers and toolbars.
        case chip
        /// Borderless label for the composer's context footer.
        case inline
    }

    var style: Style = .chip

    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(RepositoryStatus.self) private var repository
    @State private var showCreateSheet = false
    @State private var showRecovery = false
    @State private var branches: [String] = []
    @State private var switchingTo: String?
    @State private var isInitializingGit = false
    @State private var error: String?

    var body: some View {
        if let path = appState.sourceControlPath(in: windowState) {
            Group {
                switch repository.path == path ? repository.state : .loading {
                case .loading:
                    ProgressView().controlSize(.mini).accessibilityLabel("Checking repository…")
                case .notRepository:
                    initGitButton(path: path)
                case .unavailable(let reason):
                    Button { showRecovery = true } label: {
                        Label("Repository unavailable", systemImage: "exclamationmark.triangle")
                    }
                    .buttonStyle(.borderless)
                    .help("\(path)\n\(reason)")
                    .sheet(isPresented: $showRecovery) {
                        NavigationStack {
                            RepositoryUnavailableView(path: path, reason: reason)
                                .navigationTitle("Repository access")
                                .toolbar {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button("Close") { showRecovery = false }.keyboardShortcut(.cancelAction)
                                    }
                                }
                        }
                        .frame(minWidth: 420, minHeight: 360)
                    }
                case .ready(let tree):
                    branchMenu(tree: tree)
                    .help("\(Self.branchLabel(tree))\n\(path)")
                    .task(id: tree.head) {
                        let list = await GitHelper.listLocalBranches(at: tree.root)
                        if !Task.isCancelled { branches = list }
                    }
                    .sheet(isPresented: $showCreateSheet) {
                        CreateBranchSheet(currentBranch: tree.head) {
                            Task { await repository.refresh(at: path) }
                        }
                    }
                }
            }
            .id(path)
            .alert("Git action failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    static func branchLabel(_ tree: GitWorkingTree) -> String {
        tree.isDetached ? String(localized: "Detached at \(tree.head)") : tree.head
    }

    private func branchMenu(tree: GitWorkingTree) -> some View {
        let branch = Self.branchLabel(tree)
        let title = branch.count > 28 ? "\(branch.prefix(12))…\(branch.suffix(15))" : branch
        return Menu {
            if !branches.isEmpty {
                Section("Switch branch") {
                    branchChoices(tree: tree)
                }
                Divider()
            }
            createBranchButton { showCreateSheet = true }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: ClaudeTheme.size(10)))
                Text(verbatim: title)
                    .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: ClaudeTheme.size(8), weight: .semibold))
            }
            .foregroundStyle(ClaudeTheme.textSecondary)
            .padding(.horizontal, style == .inline ? 6 : 8)
            .padding(.vertical, 4)
            .background(
                style == .chip ? ClaudeTheme.surfaceSecondary : Color.clear,
                in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
            )
            .contentShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Git branch")
        .accessibilityValue(branch)
        .accessibilityIdentifier("thread-branch-menu")
    }

    private func branchChoices(tree: GitWorkingTree) -> some View {
        let currentBranch = tree.isDetached ? nil : tree.head
        return ForEach(branches, id: \.self) { name in
            Button {
                switchToBranch(name, currentBranch: currentBranch)
            } label: {
                Label(name, systemImage: name == currentBranch ? "checkmark" : "arrow.triangle.branch")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .disabled(switchingTo != nil)
            .help(name)
        }
    }

    private func createBranchButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Create new branch…", systemImage: "plus")
        }
        .accessibilityIdentifier("composer-create-branch")
    }

    private func initGitButton(path: String) -> some View {
        Button {
            guard !isInitializingGit else { return }
            isInitializingGit = true
            Task {
                error = await repository.initialize(at: path)
                isInitializingGit = false
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus.circle")
                    .font(.system(size: ClaudeTheme.size(10)))
                    .opacity(isInitializingGit ? 0 : 1)
                    .overlay { if isInitializingGit { ProgressView().controlSize(.mini) } }
                Text(isInitializingGit ? "Initializing…" : "Initialize Git")
                    .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(ClaudeTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isInitializingGit)
    }

    private func switchToBranch(_ branch: String, currentBranch: String?) {
        guard switchingTo == nil, branch != currentBranch else { return }
        switchingTo = branch
        Task {
            do {
                try await appState.switchToExistingBranch(branch, in: windowState)
            } catch {
                self.error = (error as? GitWorktreeService.WorktreeError)?.description ?? error.localizedDescription
            }
            switchingTo = nil
            if let path = appState.sourceControlPath(in: windowState) { await repository.refresh(at: path) }
        }
    }
}

// MARK: - CreateBranchSheet

struct CreateBranchSheet: View {
    /// How a new branch gets materialized for the chat.
    enum BranchMode: String, CaseIterable, Identifiable {
        /// `git worktree add -b` — isolated checkout in a sibling directory.
        case worktree
        /// `git checkout -b` in the project root — mutates the main repo.
        case checkout

        var id: String { rawValue }

        var label: LocalizedStringKey {
            switch self {
            case .worktree: "New worktree"
            case .checkout: "Branch + checkout"
            }
        }

        var hint: LocalizedStringKey {
            switch self {
            case .worktree:
                "Creates an isolated worktree so this chat works without touching the main checkout."
            case .checkout:
                "Creates the branch and checks it out in the project root, changing the main checkout."
            }
        }
    }

    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.dismiss) private var dismiss

    let currentBranch: String?
    let onCreated: () -> Void

    @State private var branchText: String = "rxcode/"
    @State private var mode: BranchMode = .worktree
    @State private var isCreating = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    private var validationError: LocalizedStringKey? {
        let trimmed = branchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Branch name is required." }
        if trimmed.hasSuffix("/") { return "Branch name cannot end with “/”." }
        if trimmed == "rxcode/" { return "Add a branch name after the prefix." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Create branch")
                    .font(.system(size: ClaudeTheme.size(16), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Branch name")
                        .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Spacer()
                    if let base = currentBranch {
                        Text("from \(base)")
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                }

                TextField("rxcode/feature-name", text: $branchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: ClaudeTheme.size(14), design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
                    .overlay(
                        RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                            .strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 0.5)
                    )
                    .focused($isFocused)
                    .disabled(isCreating)
                    .onSubmit { submit() }

                if let error = errorMessage {
                    Text(error)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.statusError)
                } else if let v = validationError {
                    Text(v)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Menu {
                    Picker("", selection: $mode) {
                        ForEach(BranchMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 6) {
                        Text(mode.label)
                            .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: ClaudeTheme.size(9), weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
                    .overlay(
                        RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                            .strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 0.5)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .disabled(isCreating)

                Text(mode.hint)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isCreating)

                Button {
                    submit()
                } label: {
                    if isCreating {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Creating…")
                        }
                    } else {
                        Text(mode == .worktree ? "Create worktree" : "Create and checkout")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(validationError != nil || isCreating)
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(ClaudeTheme.background)
        .onAppear {
            DispatchQueue.main.async { isFocused = true }
        }
    }

    private func submit() {
        let trimmed = branchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validationError == nil else { return }
        isCreating = true
        errorMessage = nil
        Task {
            do {
                switch mode {
                case .worktree:
                    try await appState.attachWorktree(branch: trimmed, in: windowState)
                case .checkout:
                    try await appState.createBranchInPlace(branch: trimmed, in: windowState)
                }
                isCreating = false
                onCreated()
                dismiss()
            } catch {
                isCreating = false
                errorMessage = (error as? GitWorktreeService.WorktreeError)?.description ?? error.localizedDescription
            }
        }
    }
}
