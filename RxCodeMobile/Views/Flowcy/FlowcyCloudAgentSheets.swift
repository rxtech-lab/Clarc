import RxCodeCore
import SwiftUI

struct FlowcyNewCloudAgentSheet: View {
    @Environment(FlowcyAgentState.self) private var agent
    @Environment(\.dismiss) private var dismiss
    @State private var action = FlowcyCloudAction()
    @State private var name = ""
    @State private var bio = ""
    @State private var instructions = ""
    @State private var modelID: String?
    @State private var models: [CloudAgentModelOption] = []
    @State private var modelError: String?
    @State private var loadingModels = false
    @State private var generatesPortrait = true
    @State private var portraitPrompt = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("Bio", text: $bio, axis: .vertical)
                        .lineLimit(2...4)
                }
                Section("Instructions") {
                    TextField("What should this agent do?", text: $instructions, axis: .vertical)
                        .lineLimit(4...10)
                }
                Section {
                    Picker("Model", selection: $modelID) {
                        Text("Server Default").tag(nil as String?)
                        ForEach(models) { model in
                            Text(model.name).tag(Optional(model.id))
                        }
                    }
                    if loadingModels {
                        ProgressView("Loading models…")
                    } else if let modelError {
                        Text(modelError).font(.caption).foregroundStyle(.secondary)
                        Button("Retry Loading Models") {
                            MobileHaptics.buttonTap()
                            Task { await loadModels() }
                        }
                    }
                }
                Section("Portrait") {
                    Toggle("Generate Portrait", isOn: $generatesPortrait)
                    if generatesPortrait {
                        TextField("Portrait description (optional)", text: $portraitPrompt, axis: .vertical)
                            .lineLimit(2...5)
                    }
                }
            }
            .navigationTitle("New Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { MobileHaptics.buttonTap(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        action.run("Creating agent…") {
                            try await agent.createCloudAgent(
                                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                bio: nonEmpty(bio), instructions: instructions, modelID: modelID,
                                avatarPrompt: generatesPortrait ? nonEmpty(portraitPrompt) : nil,
                                generateAvatar: generatesPortrait
                            )
                            dismiss()
                        }
                    }
                    .disabled(nonEmpty(name) == nil)
                }
            }
        }
        .task { await loadModels() }
        .interactiveDismissDisabled(action.status != nil)
        .flowcyCloudFeedback(action)
    }

    private func loadModels() async {
        loadingModels = true
        modelError = nil
        defer { loadingModels = false }
        do { models = try await agent.cloudModels() }
        catch is CancellationError {}
        catch { modelError = error.localizedDescription }
    }

    private func nonEmpty(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

struct FlowcyNewCloudGroupSheet: View {
    @Environment(FlowcyAgentState.self) private var agent
    @Environment(\.dismiss) private var dismiss
    var onCreate: (CloudConversation) -> Void
    @State private var action = FlowcyCloudAction()
    @State private var title = ""
    @State private var selection: Set<String> = []
    @State private var maxExchangeTurns = 6

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Group name", text: $title)
                    Stepper("Maximum agent turns: \(maxExchangeTurns)", value: $maxExchangeTurns, in: 1...20)
                        .onChange(of: maxExchangeTurns) { MobileHaptics.buttonTap() }
                }
                Section("Agents") {
                    ForEach(agent.cloudContacts) { contact in
                        Toggle(isOn: Binding(
                            get: { selection.contains(contact.id) },
                            set: { isSelected in
                                MobileHaptics.buttonTap()
                                if isSelected { selection.insert(contact.id) }
                                else { selection.remove(contact.id) }
                            }
                        )) {
                            FlowcyCloudContactRow(contact: contact)
                        }
                        .disabled(selection.count >= 20 && !selection.contains(contact.id))
                    }
                }
            }
            .navigationTitle("New Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { MobileHaptics.buttonTap(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        action.run("Creating group…") {
                            let ids = agent.cloudContacts.map(\.id).filter { selection.contains($0) }
                            let group = try await agent.createCloudGroup(
                                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                agentIDs: ids, maxExchangeTurns: maxExchangeTurns
                            )
                            onCreate(group)
                            dismiss()
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selection.isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(action.status != nil)
        .flowcyCloudFeedback(action)
    }
}
