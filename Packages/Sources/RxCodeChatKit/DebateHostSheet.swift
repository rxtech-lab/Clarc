import RxCodeCore
import SwiftUI

public struct DebateHostSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var host: AgentModel?
    @State private var search = ""
    @State private var saving = false
    @State private var error: String?
    private let planner: AgentModel?
    private let sections: [AgentModelSection]
    private let save: (AgentModel?) async throws -> Void

    public init(host: AgentModel?, planner: AgentModel?, sections: [AgentModelSection], save: @escaping (AgentModel?) async throws -> Void) {
        _host = State(initialValue: host)
        self.planner = planner
        self.sections = sections
        self.save = save
    }

    public var body: some View {
        NavigationStack {
            List {
                if search.isEmpty {
                    Section {
                        choice(nil, title: String(localized: "Use planner as host"), detail: planner?.displayName)
                    }
                }
                if let host, !sections.contains(where: { $0.models.contains(where: { $0.key == host.key }) }),
                   matches(host, section: host.provider.displayNameText) {
                    Section("Current host") {
                        choice(host, title: host.displayName, detail: host.provider.displayNameText)
                    }
                }
                ForEach(sections) { section in
                    let models = section.models.filter { matches($0, section: section.title) }
                    if !models.isEmpty {
                        Section(section.title) {
                            ForEach(models, id: \.key) { model in
                                choice(model, title: model.displayName)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            .searchable(text: $search, prompt: "Find a model or provider")
            .overlay {
                if !search.isEmpty,
                   !sections.contains(where: { section in section.models.contains { matches($0, section: section.title) } }),
                   host.map({ matches($0, section: $0.provider.displayNameText) }) != true {
                    ContentUnavailableView.search(text: search)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Edit Host")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                try await save(host)
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: host?.key)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .overlay { if saving { ProgressView("Saving host…").padding().background(.regularMaterial) } }
        .alert("Couldn’t Save Host", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func matches(_ model: AgentModel, section: String) -> Bool {
        search.isEmpty || model.displayName.localizedCaseInsensitiveContains(search)
            || section.localizedCaseInsensitiveContains(search) || model.id.localizedCaseInsensitiveContains(search)
    }

    private func choice(_ model: AgentModel?, title: String, detail: String? = nil) -> some View {
        let selected = model?.key == host?.key
        return Button {
            host = model
        } label: {
            HStack(spacing: 12) {
                if model == nil {
                    Image(systemName: "person.2").foregroundStyle(.tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(selected ? .semibold : .regular)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(model.map { "debate-host-model-\($0.key)" } ?? "debate-host-use-planner")
    }
}
