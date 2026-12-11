import RxCodeCore
import SwiftUI

struct AgentMemoryView: View {
    private enum Section: CaseIterable, Identifiable {
        case notes, documents, graph
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .notes: "Default"
            case .documents: "NoSQL"
            case .graph: "Graph DB"
            }
        }
    }

    @Environment(AppState.self) private var state
    let agent: AgentProfile
    @State private var section = Section.notes
    @State private var documentsProject: UUID?
    @State private var graphProject: UUID?

    var body: some View {
        VStack(spacing: 0) {
            Picker("Memory Type", selection: $section) {
                ForEach(Section.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 330)
            .padding(12)
            .accessibilityIdentifier("agent-memory-type")
            ClaudeThemeDivider()
            Group {
                switch section {
                case .notes:
                    AgentDefaultMemoryView(agent: agent)
                case .documents:
                    AgentDocumentMemoryView(agent: agent, project: $documentsProject)
                case .graph:
                    let scope = MemoryDatabaseScope.profile(agent.id, project: graphProject ?? agent.id)
                    VStack(spacing: 0) {
                        if !state.projects.isEmpty {
                            HStack {
                                Picker("Project", selection: $graphProject) {
                                    Text("Agent Memory").tag(nil as UUID?)
                                    ForEach(state.projects) { Text($0.name).tag(Optional($0.id)) }
                                }
                                .fixedSize()
                                Spacer()
                            }
                            .padding(12)
                            ClaudeThemeDivider()
                        }
                        AgentGraphMemoryView(scope: scope, directory: state.activeWorkspace.storageURL)
                            .id(scope)
                    }
                    .id(state.activeWorkspace.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct AgentDocumentMemoryView: View {
    @Environment(AppState.self) private var state
    let agent: AgentProfile
    @Binding var project: UUID?
    @State private var projects: [UUID] = []
    @State private var catalogError: String?
    @State private var refresh = 0

    private var projectID: UUID { project ?? agent.id }
    private var heading: String {
        projectID == agent.id ? String(localized: "Agent Memory") :
            state.sessionProject(id: projectID)?.name ?? String(localized: "Previous Project")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if projects.count > 1 {
                    Picker("Project", selection: Binding(get: { projectID }, set: { project = $0 })) {
                        ForEach(projects, id: \.self) { id in
                            Text(id == agent.id ? String(localized: "Agent Memory") : state.sessionProject(id: id)?.name ?? id.uuidString)
                                .tag(id)
                        }
                    }
                    .fixedSize()
                } else {
                    Text(heading).font(.headline)
                }
                Spacer()
                AgentMemorySettingsLink()
            }
            .padding(12)
            ClaudeThemeDivider()
            if let catalogError {
                ContentUnavailableView {
                    Label("Could Not Read Memory Scopes", systemImage: "exclamationmark.circle")
                } description: {
                    Text(catalogError)
                } actions: {
                    Button("Retry") { refresh += 1 }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AgentMemoryDocuments(scope: .profile(agent.id, project: projectID), router: state.agentMemoryDatabase)
                    .id(MemoryDatabaseScope.profile(agent.id, project: projectID))
            }
        }
        .task(id: refresh) {
            do {
                let scopes = try await state.agentMemoryDatabase.knownScopes()
                let key = MemoryDatabaseScope.profile(agent.id, project: agent.id).agent
                projects = [agent.id] + Set(scopes.filter { $0.agent == key && $0.project != agent.id }.map(\.project))
                    .sorted { $0.uuidString < $1.uuidString }
                if !projects.contains(projectID) { project = nil }
                catalogError = nil
            } catch {
                catalogError = error.localizedDescription
            }
        }
    }
}

private struct AgentMemoryDocuments: View {
    private struct DocumentDetail: Identifiable {
        let record: MemoryDatabaseRecord
        var id: String { record.id }
    }

    let scope: MemoryDatabaseScope
    let router: MemoryDatabaseRouter
    @State private var collections: [MemoryCollectionSummary] = []
    @State private var collection: String?
    @State private var records: [MemoryDatabaseRecord] = []
    @State private var nextPage: String?
    @State private var detail: DocumentDetail?
    @State private var activeStore: String?
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        VStack(spacing: 0) {
            if !collections.isEmpty {
                HStack {
                    Picker("Collection", selection: $collection) {
                        ForEach(collections, id: \.name) { summary in
                            Text("\(summary.name) (\(summary.count))").tag(Optional(summary.name))
                        }
                    }
                    .fixedSize()
                    Spacer()
                    if let activeStore { Text(activeStore).foregroundStyle(.secondary) }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await loadCatalog() } }
                        .labelStyle(.iconOnly)
                }
                .padding(12)
                ClaudeThemeDivider()
            }
            Group {
                if loading && records.isEmpty {
                    ProgressView()
                } else if let error {
                    ContentUnavailableView {
                        Label("Could Not Load Documents", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Retry") { Task { await loadCatalog() } }
                    }
                } else if records.isEmpty {
                    ContentUnavailableView("No Documents Yet", systemImage: "doc.on.doc",
                        description: Text("Documents saved by this agent in this scope will appear here."))
                } else {
                    List {
                        ForEach(records, id: \.id) { record in
                            Button { detail = DocumentDetail(record: record) } label: {
                                HStack {
                                    Label(record.id, systemImage: "doc.text")
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        if let nextPage, let collection {
                            Button("Load More") { Task { await loadRecords(collection, after: nextPage) } }
                                .disabled(loading)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await loadCatalog() }
        .task(id: collection) {
            if let collection { await loadRecords(collection) }
        }
        .sheet(item: $detail) { detail in
            AgentMemoryDocumentSheet(record: detail.record)
        }
    }

    private func loadCatalog() async {
        loading = true
        error = nil
        do {
            activeStore = try await router.status(scope).active.title
            let summaries = try await router.collections(scope)
            try Task.checkCancellation()
            collections = summaries.sorted { $0.name < $1.name }
            let previous = collection
            if !collections.contains(where: { $0.name == collection }) { collection = collections.first?.name }
            if let collection, collection == previous { await loadRecords(collection) }
            if collection == nil { records = []; nextPage = nil; loading = false }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func loadRecords(_ name: String, after token: String? = nil) async {
        if token == nil { records = []; nextPage = nil }
        loading = true
        error = nil
        do {
            let page = try await router.search(.init(collection: name, limit: 30, pageToken: token), scope: scope)
            guard !Task.isCancelled, collection == name else { return }
            records += page.records
            nextPage = page.pageToken
            loading = false
        } catch {
            guard !Task.isCancelled, collection == name else { return }
            self.error = error.localizedDescription
            loading = false
        }
    }
}

private struct AgentMemoryDocumentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let record: MemoryDatabaseRecord

    private var bodyJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(record.document)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(bodyJSON).font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle(record.id)
            .toolbar { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .frame(minWidth: 460, minHeight: 360, maxHeight: .infinity)
    }
}
