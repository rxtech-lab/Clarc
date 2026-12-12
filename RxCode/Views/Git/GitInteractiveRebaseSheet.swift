import RxCodeCore
import SwiftUI

struct GitInteractiveRebaseSheet: View {
    let store: GitWorkflowStore
    let base: GitCommit
    @State private var steps: [GitRebaseStep]
    @State private var path: [String] = []
    @State private var running = false
    @State private var error: GitOperationFailure?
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
                failure: error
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
            let failure = await GitOperationFailure.run("Interactive Rebase") {
                await GitWorkflow.interactiveRebase(plan, base: base.parents.first, at: store.root)
            }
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
