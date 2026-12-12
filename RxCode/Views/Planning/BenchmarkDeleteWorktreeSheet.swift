import RxCodeCore
import SwiftUI

struct BenchmarkDeleteWorktreeSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let chat: ChatSession.Summary
    @State private var review: BenchmarkWorktreeRemoval?
    @State private var discardChanges = false
    @State private var deleting = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Agent", value: chat.benchmarkName)
                    LabeledContent("Branch", value: chat.worktreeBranch ?? "")
                    LabeledContent("Folder") {
                        Text(verbatim: chat.worktreePath ?? "").textSelection(.enabled)
                    }
                } footer: {
                    Text("The Git branch and its commits will stay in the repository. This agent’s chat will become read-only. Other agents can continue working.")
                }
                if let review, review.hasChanges {
                    WorktreeRemovalFiles(status: review.status, force: $discardChanges)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Delete Worktree")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Delete Worktree", role: .destructive) { remove() }
                        .disabled(review == nil || (review?.hasChanges == true && !discardChanges)
                                  || app.sessionActivity[chat.id]?.isStreaming == true)
                        .accessibilityIdentifier("benchmark-confirm-delete-worktree")
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 520, maxWidth: .infinity, minHeight: 410, idealHeight: 500, maxHeight: .infinity)
        .disabled(deleting)
        .interactiveDismissDisabled(deleting)
        .overlay {
            if deleting { PlanningProgress(label: "Deleting worktree…") }
            else if review == nil && error == nil { PlanningProgress(label: "Checking worktree…") }
        }
        .task {
            do { review = try await app.benchmarkWorktreeRemoval(for: chat) }
            catch where !Task.isCancelled { self.error = error.localizedDescription }
            catch {}
        }
        .alert("Couldn’t Delete Worktree", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { dismiss() }
        } message: { Text(error ?? "") }
    }

    private func remove() {
        guard let review, !deleting else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await app.deleteBenchmarkWorktree(for: chat, reviewed: review, discardChanges: discardChanges)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
