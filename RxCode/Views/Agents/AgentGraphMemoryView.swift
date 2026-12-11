import RxCodeCore
import SwiftUI

struct AgentGraphMemoryView: View {
    private struct Editor: Identifiable {
        let id: UUID
        var label = ""
        var source: UUID?
        var target: UUID?

        var isRelationship: Bool { source != nil }
    }

    let scope: MemoryDatabaseScope
    let directory: URL
    @State private var graph = AgentMemoryGraph()
    @State private var selected: UUID?
    @State private var query = ""
    @State private var editor: Editor?
    @State private var deletion: AgentMemoryGraph.Change?
    @State private var error: String?
    @State private var loading = true
    @State private var saving = false

    private let store = AgentGraphMemoryStore.shared

    private var entities: [AgentMemoryGraph.Entity] {
        graph.entities.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var visibleEntities: [AgentMemoryGraph.Entity] {
        entities.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Find Entities", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Spacer()
                Button("Add Entity", systemImage: "plus") { editor = Editor(id: UUID()) }
                Button("Add Relationship", systemImage: "point.3.connected.trianglepath.dotted") {
                    guard let source = selected ?? entities.first?.id else { return }
                    editor = Editor(id: UUID(), source: source, target: entities.first { $0.id != source }?.id ?? source)
                }
                .disabled(entities.isEmpty)
            }
            .padding(12)
            ClaudeThemeDivider()
            contents
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(saving || loading)
        .task { await reload() }
        .sheet(item: $editor) { item in
            EditorSheet(editor: item, entities: entities) { item in
                if let source = item.source, let target = item.target {
                    save(.saveRelationship(.init(id: item.id, source: source, target: target, label: item.label)))
                } else {
                    save(.saveEntity(.init(id: item.id, name: item.label)))
                }
            }
        }
        .confirmationDialog("Delete from Graph Memory?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), presenting: deletion) { change in
            Button("Delete", role: .destructive) { save(change) }
        } message: { change in
            if case .deleteEntity = change {
                Text("The entity and its connected relationships will be deleted.")
            }
        }
        .alert("Graph Memory", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .overlay {
            if saving || loading {
                ProgressView(saving ? "Saving Graph…" : "Loading Graph…")
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    @ViewBuilder private var contents: some View {
        if entities.isEmpty {
            ContentUnavailableView("No Entities Yet", systemImage: "point.3.connected.trianglepath.dotted",
                description: Text("Add an entity, then connect it to others with relationships."))
        } else if visibleEntities.isEmpty {
            ContentUnavailableView("No Matching Entities", systemImage: "magnifyingglass")
        } else {
            HSplitView {
                List(selection: $selected) {
                    Section("Entities") {
                        ForEach(visibleEntities) { entity in
                            Label(entity.name, systemImage: "circle.circle").tag(entity.id)
                                .contextMenu {
                                    Button("Rename Entity…") { editor = Editor(id: entity.id, label: entity.name) }
                                    Button("Delete Entity…", role: .destructive) { deletion = .deleteEntity(entity.id) }
                                }
                        }
                    }
                }
                .frame(minWidth: 180, idealWidth: 220)
                if let entity = visibleEntities.first(where: { $0.id == selected }) {
                    relationships(for: entity)
                } else {
                    ContentUnavailableView("Select an Entity", systemImage: "circle.circle")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func relationships(for entity: AgentMemoryGraph.Entity) -> some View {
        let links = graph.relationships.filter { $0.source == entity.id || $0.target == entity.id }
        return List {
            Section("Relationships for \(entity.name)") {
                if links.isEmpty { Text("No relationships yet").foregroundStyle(.secondary) }
                ForEach(links) { link in
                    let other = link.source == entity.id ? link.target : link.source
                    let name = entities.first { $0.id == other }?.name ?? ""
                    VStack(alignment: .leading, spacing: 4) {
                        Label(link.label, systemImage: link.source == entity.id ? "arrow.right" : "arrow.left")
                        Button(name) { query = ""; selected = other }
                            .buttonStyle(.link)
                    }
                    .contextMenu {
                        Button("Edit Relationship…") {
                            editor = Editor(id: link.id, label: link.label, source: link.source, target: link.target)
                        }
                        Button("Delete Relationship…", role: .destructive) { deletion = .deleteRelationship(link.id) }
                    }
                }
            }
        }
    }

    private func reload() async {
        defer { loading = false }
        do {
            graph = try await store.read(scope: scope, in: directory)
            selected = entities.first?.id
        } catch { self.error = error.localizedDescription }
    }

    private func save(_ change: AgentMemoryGraph.Change) {
        editor = nil
        saving = true
        Task {
            defer { saving = false }
            do {
                graph = try await store.apply(change, scope: scope, in: directory)
                if case .saveEntity(let entity) = change { query = ""; selected = entity.id }
                if !entities.contains(where: { $0.id == selected }) { selected = entities.first?.id }
            } catch { self.error = error.localizedDescription }
        }
    }

    private struct EditorSheet: View {
        @Environment(\.dismiss) private var dismiss
        @State var editor: Editor
        let entities: [AgentMemoryGraph.Entity]
        let save: (Editor) -> Void

        var body: some View {
            NavigationStack {
                Form {
                    TextField(editor.isRelationship ? "Relationship" : "Name", text: $editor.label)
                    if editor.isRelationship {
                        Picker("From", selection: $editor.source) { options }
                        Picker("To", selection: $editor.target) { options }
                    }
                }
                .formStyle(.grouped)
                .navigationTitle(editor.isRelationship ? "Relationship" : "Entity")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save(editor) }.keyboardShortcut(.defaultAction)
                            .disabled(editor.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .frame(minWidth: 400, minHeight: 320, maxHeight: .infinity)
        }

        private var options: some View {
            ForEach(entities) { Text($0.name).tag(Optional($0.id)) }
        }
    }
}
