import RxCodeCore
import SwiftUI

public struct AgentFallbackSettings: View {
    @Binding private var profile: AgentProfile
    private let sections: [AgentModelSection]
    @State private var editing = false

    public init(profile: Binding<AgentProfile>, sections: [AgentModelSection]) {
        _profile = profile
        self.sections = sections
    }

    private var models: [AgentModel] {
        profile.orderedFallbacks(after: profile.agent.provider, model: profile.agent.model)
    }

    public var body: some View {
        Button {
            editing = true
        } label: {
            LabeledContent("Fallback models") {
                Text(models.isEmpty ? String(localized: "None") : String(models.count))
                Image(systemName: "chevron.right").font(.caption)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onChange(of: profile.agent) { _, _ in profile.fallbackModels = models }
        .sheet(isPresented: $editing) {
            AgentFallbackEditor(primary: profile.agent, sections: sections, models: models) {
                profile.fallbackModels = $0
            }
        }
    }
}

struct AgentFallbackEditor: View {
    @Environment(\.dismiss) private var dismiss
    let primary: TaskAgentConfig
    let sections: [AgentModelSection]
    @State var models: [AgentModel]
    let save: ([AgentModel]) -> Void
    @State private var adding = false
    @State private var removing: AgentModel?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(models, id: \.key) { model in
                        if let index = models.firstIndex(where: { $0.key == model.key }) {
                            row(model, index: index)
                        }
                    }
                    Button("Add Model", systemImage: "plus") { adding = true }
                } header: {
                    Text("Retry order")
                } footer: {
                    Text("If the primary model is unavailable, the agent and its helpers try these models in order. Each provider may receive your request and recent messages.")
                        .font(.footnote)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Fallback Models")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save(models); dismiss() }
                }
            }
            .navigationDestination(isPresented: $adding) { choices }
            .confirmationDialog("Remove fallback model?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), titleVisibility: .visible, presenting: removing) { model in
                Button("Remove \(model.displayName)", role: .destructive) { models.removeAll { $0.key == model.key } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 500, minHeight: 420, idealHeight: 500, maxHeight: .infinity)
        #else
        .sensoryFeedback(.selection, trigger: models)
        #endif
    }

    private func row(_ model: AgentModel, index: Int) -> some View {
        let section = sections.first { $0.models.contains { $0.key == model.key } }
        return HStack {
            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading) {
                Text(model.displayName)
                HStack {
                    Text(section?.title ?? model.provider.displayNameText)
                    if !model.provider.supportsMainAgentRole { Text("Helpers only") }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Move up", systemImage: "arrow.up") {
                models.swapAt(index, index - 1)
            }.disabled(index == 0)
            Button("Move down", systemImage: "arrow.down") {
                models.swapAt(index, index + 1)
            }.disabled(index + 1 == models.count)
            Button("Remove", systemImage: "minus.circle", role: .destructive) { removing = model }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        #if os(iOS)
        .controlSize(.large)
        #endif
    }

    private var choices: some View {
        List {
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.models, id: \.key) { model in
                        let primaryModel = model.provider == primary.provider && model.id == primary.model
                        let selected = models.contains { $0.key == model.key }
                        Button {
                            models.append(model)
                            adding = false
                        } label: {
                            HStack {
                                Text(model.displayName)
                                Spacer()
                                if !model.provider.supportsMainAgentRole {
                                    Text("Helpers only").font(.caption).foregroundStyle(.secondary)
                                }
                                if primaryModel { Text("Primary").foregroundStyle(.secondary) }
                                else if selected { Image(systemName: "checkmark") }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(primaryModel || selected)
                    }
                }
            }
        }
        .overlay {
            if sections.allSatisfy({ $0.models.isEmpty }) {
                ContentUnavailableView("No Models Available", systemImage: "cpu")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Add Fallback Model")
    }
}
