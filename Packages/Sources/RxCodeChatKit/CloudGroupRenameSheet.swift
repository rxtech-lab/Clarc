import SwiftUI

public struct CloudGroupRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var saving = false
    @State private var error: String?

    private let currentName: String
    private let onSave: (String) async throws -> Void

    public init(name: String, onSave: @escaping (String) async throws -> Void) {
        currentName = name
        _name = State(initialValue: name)
        self.onSave = onSave
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !saving && !trimmedName.isEmpty && trimmedName.utf16.count <= 120 && trimmedName != currentName
    }

    public var body: some View {
        NavigationStack {
            Form {
                TextField("Group name", text: $name)
                    .accessibilityIdentifier("cloud-group-rename-name")
                    .onSubmit(save)
            }
            .formStyle(.grouped)
            .navigationTitle("Rename Group")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(!canSave)
                        .accessibilityIdentifier("cloud-group-rename-save")
                }
            }
            .disabled(saving)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 300, idealHeight: 420, maxHeight: .infinity)
        #endif
        .interactiveDismissDisabled(saving)
        .overlay {
            if saving {
                ProgressView("Renaming group…")
                    .padding()
                    .background(.regularMaterial, in: .rect(cornerRadius: 14))
            }
        }
        .alert("Couldn’t Rename Group", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func save() {
        guard canSave else { return }
        let title = trimmedName
        saving = true
        Task {
            defer { saving = false }
            do {
                try await onSave(title)
                dismiss()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
