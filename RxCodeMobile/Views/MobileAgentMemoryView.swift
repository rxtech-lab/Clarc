import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import UIKit

/// Agent Memory tab on mobile: Default notes, NoSQL document collections, and interactive 3D/2D Graph DB.
struct MobileAgentMemoryView: View {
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

    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID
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
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .accessibilityIdentifier("mobile-agent-memory-type")
            .onChange(of: section) { _, _ in MobileHaptics.buttonTap() }

            Divider()

            Group {
                switch section {
                case .notes:
                    defaultNotesView
                case .documents:
                    MobileAgentDocumentMemoryView(agentID: agentID, project: $documentsProject)
                case .graph:
                    MobileAgentGraphMemoryView(agentID: agentID, project: $graphProject)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var defaultNotesView: some View {
        let notes = state.agentHub.memory(for: agentID)
        return List(notes) { note in
            MarkdownContentView(text: note.content, style: .rxCodeCompact)
        }
        .overlay {
            if notes.isEmpty {
                ContentUnavailableView(
                    "No Memory Yet",
                    systemImage: "brain",
                    description: Text("Notes remembered by this agent will appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - NoSQL Documents

private struct MobileAgentDocumentMemoryView: View {
    private struct DocumentDetail: Identifiable {
        let record: MemoryDatabaseRecord
        var id: String { record.id }
    }

    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID
    @Binding var project: UUID?

    @State private var scopes: [AgentResultPayload.MemoryScopeOption] = []
    @State private var collections: [MemoryCollectionSummary] = []
    @State private var selectedCollection: String?
    @State private var records: [MemoryDatabaseRecord] = []
    @State private var nextPage: String?
    @State private var activeStore: String?
    @State private var detail: DocumentDetail?
    @State private var loadingScopes = true
    @State private var loadingCatalog = false
    @State private var loadingRecords = false
    @State private var error: String?

    private var projectID: UUID { project ?? agentID }

    private var activeScopeName: String {
        if let option = scopes.first(where: { $0.id == projectID }) { return option.name }
        if projectID == agentID { return String(localized: "Agent Memory") }
        return state.projects.first(where: { $0.id == projectID })?.name ?? String(localized: "Project")
    }

    var body: some View {
        Group {
            if !state.isPaired {
                ContentUnavailableView(
                    "Connect to Mac",
                    systemImage: "laptopcomputer.slash",
                    description: Text("Pair with RxCode on your Mac to browse NoSQL agent memory.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    scopeAndCollectionBar
                    Divider()
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .overlay {
                    if (loadingScopes || loadingCatalog || loadingRecords) && records.isEmpty && error == nil {
                        ProgressView("Loading Memory…")
                            .padding(16)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .task(id: state.isPaired) {
                    guard state.isPaired else { return }
                    await loadScopesAndCatalog()
                }
                .task(id: projectID) {
                    guard state.isPaired, !loadingScopes else { return }
                    await loadCatalog()
                }
                .task(id: selectedCollection) {
                    guard state.isPaired, let selectedCollection else { return }
                    await loadRecords(selectedCollection)
                }
                .sheet(item: $detail) { item in
                    MobileAgentMemoryDocumentSheet(record: item.record)
                }
            }
        }
    }

    private var scopeAndCollectionBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if scopes.count > 1 {
                    Menu {
                        ForEach(scopes) { option in
                            Button {
                                MobileHaptics.buttonTap()
                                project = option.id == agentID ? nil : option.id
                            } label: {
                                if option.id == projectID {
                                    Label(option.name, systemImage: "checkmark")
                                } else {
                                    Text(option.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                            Text(activeScopeName)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Text(activeScopeName)
                        .font(.subheadline.weight(.semibold))
                }

                Spacer(minLength: 0)

                if let activeStore {
                    Text(activeStore)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                }

                Button {
                    MobileHaptics.buttonTap()
                    Task { await loadScopesAndCatalog() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(loadingScopes || loadingCatalog || loadingRecords)
                .accessibilityLabel("Refresh")
            }

            if !collections.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(collections, id: \.name) { summary in
                            let isSelected = selectedCollection == summary.name
                            Button {
                                MobileHaptics.buttonTap()
                                selectedCollection = summary.name
                            } label: {
                                Text("\(summary.name) (\(summary.count))")
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if let error {
            ContentUnavailableView {
                Label("Could Not Load Documents", systemImage: "exclamationmark.circle")
            } description: {
                Text(error)
            } actions: {
                Button("Retry") {
                    MobileHaptics.buttonTap()
                    Task { await loadScopesAndCatalog() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !loadingScopes && !loadingCatalog && !loadingRecords && records.isEmpty {
            ContentUnavailableView(
                "No Documents Yet",
                systemImage: "doc.on.doc",
                description: Text("Documents saved by this agent in this scope will appear here.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(records, id: \.id) { record in
                    Button {
                        MobileHaptics.buttonTap()
                        detail = DocumentDetail(record: record)
                    } label: {
                        HStack {
                            Label(record.id, systemImage: "doc.text")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if let nextPage, let selectedCollection {
                    Button {
                        MobileHaptics.buttonTap()
                        Task { await loadRecords(selectedCollection, after: nextPage) }
                    } label: {
                        HStack {
                            Spacer()
                            if loadingRecords {
                                ProgressView()
                            } else {
                                Text("Load More")
                            }
                            Spacer()
                        }
                    }
                    .disabled(loadingRecords)
                }
            }
            .refreshable {
                await loadCatalog()
            }
        }
    }

    private func loadScopesAndCatalog() async {
        loadingScopes = true
        error = nil
        do {
            let response = try await state.performAgentRequest(
                AgentRequestPayload(operation: .memoryListScopes, agentID: agentID)
            )
            let fetched = response.memoryScopes ?? [.init(id: agentID, name: String(localized: "Agent Memory"))]
            scopes = fetched
            if !fetched.contains(where: { $0.id == projectID }) {
                project = nil
            }
            loadingScopes = false
            await loadCatalog()
        } catch {
            loadingScopes = false
            self.error = error.localizedDescription
            MobileHaptics.connectionError()
        }
    }

    private func loadCatalog() async {
        loadingCatalog = true
        error = nil
        do {
            let response = try await state.performAgentRequest(
                AgentRequestPayload(
                    operation: .memoryListCollections,
                    agentID: agentID,
                    memoryProjectID: projectID
                )
            )
            let catalog = response.memoryCatalog
            activeStore = catalog?.activeStore
            collections = (catalog?.collections ?? []).sorted { $0.name < $1.name }
            let previous = selectedCollection
            if !collections.contains(where: { $0.name == selectedCollection }) {
                selectedCollection = collections.first?.name
            }
            loadingCatalog = false
            if let current = selectedCollection, current == previous {
                await loadRecords(current)
            } else if selectedCollection == nil {
                records = []
                nextPage = nil
            }
        } catch {
            loadingCatalog = false
            self.error = error.localizedDescription
            MobileHaptics.connectionError()
        }
    }

    private func loadRecords(_ collection: String, after token: String? = nil) async {
        if token == nil {
            records = []
            nextPage = nil
        }
        loadingRecords = true
        error = nil
        do {
            let response = try await state.performAgentRequest(
                AgentRequestPayload(
                    operation: .memoryListDocuments,
                    agentID: agentID,
                    memoryProjectID: projectID,
                    memoryCollection: collection,
                    memoryPageToken: token
                )
            )
            guard selectedCollection == collection else { return }
            let page = response.memoryPage
            records += page?.records ?? []
            nextPage = page?.pageToken
            loadingRecords = false
        } catch {
            guard selectedCollection == collection else { return }
            loadingRecords = false
            self.error = error.localizedDescription
            MobileHaptics.connectionError()
        }
    }
}

private struct MobileAgentMemoryDocumentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let record: MemoryDatabaseRecord
    @State private var copied = false

    private var bodyJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(record.document)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(bodyJSON)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle(record.id)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = bodyJSON
                        copied = true
                        MobileHaptics.connected()
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        MobileHaptics.buttonTap()
                        dismiss()
                    }
                }
            }
        }
    }
}
