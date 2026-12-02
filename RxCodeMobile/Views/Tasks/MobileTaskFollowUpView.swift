import RxCodeCore
import RxCodeSync
import SwiftUI

// MARK: - Follow-up

/// Sends a follow-up message into a task's existing chat, which moves the task
/// back into progress.
struct MobileTaskFollowUpView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let task: ProjectTask

    @State private var text = ""
    @State private var isSending = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
    }

    var body: some View {
        Form {
            Section {
                TextField("Ask the agent to change something…", text: $text, axis: .vertical)
                    .lineLimit(3...12)
                    .focused($isFocused)
                    .accessibilityIdentifier("task-follow-up-text")
            } header: {
                Text(task.title)
            } footer: {
                Text("Continues the task's existing chat and moves it back into progress.")
            }
        }
        .navigationTitle("Follow-up")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { isFocused = true }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isSending {
                    ProgressView()
                } else {
                    Button("Send") { send() }
                        .disabled(!canSend)
                        .accessibilityIdentifier("task-follow-up-send")
                }
            }
        }
        .interactiveDismissDisabled(isSending)
        .mobileTaskErrorAlert($errorMessage)
    }

    private func send() {
        guard canSend else { return }
        isSending = true
        let text = text
        Task {
            defer { isSending = false }
            do {
                try await state.sendTaskFollowUp(task, text: text)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
