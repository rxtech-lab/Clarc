import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct CloudAgentMemoryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var memories: [CloudAgentMemoryRecord] = []
    @State private var loaded = false
    @State private var newMemory = false
    @State private var selected: CloudAgentMemoryRecord?

    let agent: CloudAgentContact
    let api: CloudAgentClient

    var body: some View {
        CloudProfileSheet(title: "Memory", action: action) {
            Group {
                if !loaded {
                    ProgressView()
                } else if memories.isEmpty {
                    ContentUnavailableView("No memories", systemImage: "brain")
                } else {
                    List(memories, id: \.id) { memory in
                        Button { selected = memory } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                LabeledContent(memory.key ?? "Untitled", value: memory.scope.capitalized)
                                MarkdownContentView(text: memory.content, style: .rxCodeCompact)
                                    .frame(maxHeight: 72, alignment: .topLeading)
                                    .clipped()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem { Button("New Memory", systemImage: "plus") { newMemory = true } }
            }
        }
        .task { await load() }
        .sheet(isPresented: $newMemory) {
            CloudMemoryEditor(agentID: agent.id, api: api, record: nil, onSaved: load)
        }
        .sheet(item: $selected) { record in
            CloudMemoryEditor(agentID: agent.id, api: api, record: record, onSaved: load)
        }
    }

    private func load() async {
        do { memories = try await api.memories(agentId: agent.id) }
        catch { if !Task.isCancelled { action.error = error.localizedDescription } }
        loaded = true
    }
}

private struct CloudMemoryEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var scope: String
    @State private var key: String
    @State private var content: String
    @State private var tags: String
    @State private var confirmsDeletion = false

    let agentID: String
    let api: CloudAgentClient
    let record: CloudAgentMemoryRecord?
    let onSaved: () async -> Void

    init(agentID: String, api: CloudAgentClient, record: CloudAgentMemoryRecord?, onSaved: @escaping () async -> Void) {
        self.agentID = agentID
        self.api = api
        self.record = record
        self.onSaved = onSaved
        _scope = State(initialValue: record?.scope ?? "private")
        _key = State(initialValue: record?.key ?? "")
        _content = State(initialValue: record?.content ?? "")
        _tags = State(initialValue: record?.tags.joined(separator: ", ") ?? "")
    }

    var body: some View {
        CloudProfileSheet(title: record == nil ? "New Memory" : "Edit Memory", action: action) {
            Form {
                Picker("Scope", selection: $scope) {
                    Text("Private").tag("private")
                    Text("Shared").tag("shared")
                }
                .disabled(record != nil)
                TextField("Key", text: $key)
                TextField("Content", text: $content, axis: .vertical).lineLimit(5...16)
                TextField("Tags (comma separated)", text: $tags)
                if record != nil {
                    Button("Delete Memory…", role: .destructive) { confirmsDeletion = true }
                }
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(cloudOptional(content) == nil)
                }
            }
        }
        .confirmationDialog("Delete this memory?", isPresented: $confirmsDeletion) {
            Button("Delete Memory", role: .destructive) {
                guard let record else { return }
                action.perform("Deleting memory…") {
                    try await api.deleteMemory(memoryId: record.id)
                    await onSaved()
                    dismiss()
                }
            }
        }
    }

    private func save() {
        action.perform("Saving memory…") {
            let tagList = tags.split(separator: ",").compactMap { cloudOptional(String($0)) }
            if let record {
                _ = try await api.updateMemory(memoryId: record.id, key: cloudOptional(key), content: content, tags: tagList)
            } else {
                _ = try await api.createMemory(
                    scope: scope, agentId: scope == "private" ? agentID : nil,
                    key: cloudOptional(key), content: content, tags: tagList
                )
            }
            await onSaved()
            dismiss()
        }
    }
}
