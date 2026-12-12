import RxCodeCore
import SwiftUI

extension MobileAgentGraphMemoryView {
    struct Editor: Identifiable {
        let id: UUID
        var label = ""
        var source: UUID?
        var target: UUID?

        var isRelationship: Bool { source != nil }
    }

    struct MobileAgentGraphEditorSheet: View {
        @Environment(\.dismiss) private var dismiss
        @State var editor: Editor
        let entities: [AgentMemoryGraph.Entity]
        let save: (Editor) -> Void

        var body: some View {
            NavigationStack {
                Form {
                    TextField(editor.isRelationship ? "Relationship" : "Name", text: $editor.label)
                    if editor.isRelationship {
                        Picker("From", selection: $editor.source) {
                            ForEach(entities) { Text($0.name).tag(Optional($0.id)) }
                        }
                        Picker("To", selection: $editor.target) {
                            ForEach(entities) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                }
                .navigationTitle(editor.isRelationship ? "Relationship" : "Entity")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            MobileHaptics.buttonTap()
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            MobileHaptics.buttonTap()
                            save(editor)
                        }
                        .disabled(editor.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
