import RxCodeCore
import SwiftUI

struct CloudAgentNotebookView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var collections: [CloudNotebookCollection] = []
    @State private var collection = ""
    @State private var documents: [CloudAgentNotebookDoc] = []
    @State private var loaded = false
    @State private var newDocument = false
    @State private var selected: CloudAgentNotebookDoc?

    let agent: CloudAgentContact
    let api: CloudAgentClient

    var body: some View {
        CloudProfileSheet(title: "Notebook", action: action) {
            Group {
                if !loaded {
                    ProgressView()
                } else if collections.isEmpty {
                    ContentUnavailableView("No notebook collections", systemImage: "book.closed")
                } else {
                    List {
                        Picker("Collection", selection: $collection) {
                            ForEach(collections, id: \.collection) { item in
                                Text("\(item.collection) (\(item.count))").tag(item.collection)
                            }
                        }
                        ForEach(documents, id: \.id) { document in
                            Button(document.docKey) { selected = document }
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem { Button("New Document", systemImage: "plus") { newDocument = true } }
            }
        }
        .task { await loadCollections() }
        .task(id: collection) { await loadDocuments(in: collection) }
        .sheet(isPresented: $newDocument) {
            CloudNotebookEditor(agentID: agent.id, api: api, record: nil, collection: collection, onSaved: refresh)
        }
        .sheet(item: $selected) { record in
            CloudNotebookEditor(agentID: agent.id, api: api, record: record, collection: record.collection, onSaved: refresh)
        }
    }

    private func refresh(_ name: String) async {
        await loadCollections(preferred: name)
        if collection == name { await loadDocuments(in: name) }
    }

    private func loadCollections(preferred: String? = nil) async {
        do {
            collections = try await api.notebookCollections(agentId: agent.id)
            let name = preferred ?? collection
            collection = collections.contains { $0.collection == name } ? name : (collections.first?.collection ?? "")
        } catch {
            if !Task.isCancelled { action.error = error.localizedDescription }
        }
        loaded = true
    }

    private func loadDocuments(in name: String) async {
        guard !name.isEmpty else { documents = []; return }
        do {
            let result = try await api.notebookDocuments(agentId: agent.id, collection: name)
            guard !Task.isCancelled, collection == name else { return }
            documents = result
        } catch {
            if !Task.isCancelled { action.error = error.localizedDescription }
        }
    }
}

private struct CloudNotebookEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var collection: String
    @State private var key: String
    @State private var json: String
    @State private var confirmsDeletion = false

    let agentID: String
    let api: CloudAgentClient
    let record: CloudAgentNotebookDoc?
    let onSaved: (String) async -> Void

    init(agentID: String, api: CloudAgentClient, record: CloudAgentNotebookDoc?, collection: String, onSaved: @escaping (String) async -> Void) {
        self.agentID = agentID
        self.api = api
        self.record = record
        self.onSaved = onSaved
        _collection = State(initialValue: collection)
        _key = State(initialValue: record?.docKey ?? "")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try? encoder.encode(record?.document ?? [:])
        _json = State(initialValue: data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
    }

    var body: some View {
        CloudProfileSheet(title: record == nil ? "New Document" : "Edit Document", action: action) {
            Form {
                TextField("Collection", text: $collection).disabled(record != nil)
                TextField("Document key", text: $key).disabled(record != nil)
                TextField("JSON object", text: $json, axis: .vertical)
                    .lineLimit(8...20)
                    .font(.system(.body, design: .monospaced))
                if record != nil {
                    Button("Delete Document…", role: .destructive) { confirmsDeletion = true }
                }
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(cloudOptional(collection) == nil)
                }
            }
        }
        .confirmationDialog("Delete this document?", isPresented: $confirmsDeletion) {
            Button("Delete Document", role: .destructive) {
                guard let record else { return }
                action.perform("Deleting document…") {
                    try await api.deleteNotebookDocument(
                        agentId: agentID, collection: record.collection, docKey: record.docKey, revision: record.revision
                    )
                    await onSaved(record.collection)
                    dismiss()
                }
            }
        }
    }

    private func save() {
        guard let name = cloudOptional(collection) else { return }
        guard let document = try? JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8)) else {
            action.error = "Enter a valid JSON object."
            return
        }
        action.perform("Saving document…") {
            if let record {
                let removed = record.document.keys.filter { document[$0] == nil }
                _ = try await api.updateNotebookDocument(
                    agentId: agentID, collection: name, docKey: record.docKey, revision: record.revision,
                    set: document, unset: Array(removed)
                )
            } else {
                _ = try await api.insertNotebookDocument(
                    agentId: agentID, collection: name, docKey: cloudOptional(key), document: document
                )
            }
            await onSaved(name)
            dismiss()
        }
    }
}
