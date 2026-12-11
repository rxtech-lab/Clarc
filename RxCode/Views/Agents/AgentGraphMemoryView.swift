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
    private let loadsFromStore: Bool

    @State private var model: AgentGraphSceneModel
    @State private var query = ""
    @State private var filterExpanded = true
    @State private var canvasSize: CGSize = .zero
    @State private var popover: AgentGraphElementRef?
    @State private var popoverTask: Task<Void, Never>?
    @State private var showsElements = false
    @State private var editor: Editor?
    @State private var deletion: AgentMemoryGraph.Change?
    @State private var error: String?
    @State private var loading: Bool
    @State private var saving = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let store = AgentGraphMemoryStore.shared

    init(scope: MemoryDatabaseScope, directory: URL) {
        self.scope = scope
        self.directory = directory
        self.loadsFromStore = true
        self._model = State(initialValue: AgentGraphSceneModel())
        self._loading = State(initialValue: true)
    }

    #if DEBUG
    init(previewGraph: AgentMemoryGraph, mode: AgentGraphViewMode = .globe) {
        self.scope = .profile(UUID())
        self.directory = FileManager.default.temporaryDirectory
        self.loadsFromStore = false
        self._model = State(initialValue: AgentGraphSceneModel(previewGraph: previewGraph, mode: mode))
        self._loading = State(initialValue: false)
    }
    #endif

    private var entities: [AgentMemoryGraph.Entity] {
        model.graph.entities.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbarBar
            ClaudeThemeDivider()
            canvasStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(saving || loading)
        .task {
            guard loadsFromStore else { return }
            await reload()
        }
        .onChange(of: query) { _, next in
            model.applyFilter(query: next)
        }
        .onChange(of: model.inspected) { _, inspected in
            if inspected == nil {
                popoverTask?.cancel()
                popover = nil
            }
        }
        .sheet(item: $editor) { item in
            EditorSheet(editor: item, entities: entities) { saved in
                if let source = saved.source, let target = saved.target {
                    save(.saveRelationship(.init(id: saved.id, source: source, target: target, label: saved.label)))
                } else {
                    save(.saveEntity(.init(id: saved.id, name: saved.label)))
                }
            }
        }
        .sheet(isPresented: $showsElements) {
            AgentGraphElementsSheet(
                model: model,
                onOpen: { element in
                    open(element, size: canvasSize)
                },
                onEdit: { presentEditor(for: $0) },
                onDelete: { requestDelete(for: $0) }
            )
        }
        .confirmationDialog(
            "Delete from Graph Memory?",
            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
            presenting: deletion
        ) { change in
            Button("Delete", role: .destructive) { save(change) }
        } message: { change in
            if case .deleteEntity = change {
                Text("The entity and its connected relationships will be deleted.")
            } else {
                Text("This relationship will be removed from the graph.")
            }
        }
        .alert("Graph Memory", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .overlay {
            if saving || loading {
                ProgressView(saving ? "Saving Graph…" : "Loading Graph…")
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: - Top Bar

    private var toolbarBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Find Entities", text: $query)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("agent-graph-search")
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
            .frame(maxWidth: 230)

            Spacer()

            Button("Elements", systemImage: "list.bullet") {
                dismissPopover()
                showsElements = true
            }
            .disabled(entities.isEmpty)
            .accessibilityIdentifier("agent-graph-elements")

            Button("Add Entity", systemImage: "plus") {
                dismissPopover()
                editor = Editor(id: UUID())
            }
            .accessibilityIdentifier("agent-graph-add-entity")

            Button("Add Relationship", systemImage: "point.3.connected.trianglepath.dotted") {
                openNewRelationship(source: selectedEntityID)
            }
            .disabled(entities.isEmpty)
            .accessibilityIdentifier("agent-graph-add-relationship")

            if loadsFromStore {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await reload() }
                }
                .labelStyle(.iconOnly)
                .help("Reload graph from disk")
                .accessibilityIdentifier("agent-graph-refresh")
            }
        }
        .padding(12)
    }

    private var selectedEntityID: UUID? {
        if case .entity(let id)? = model.inspected { return id }
        return entities.first?.id
    }

    // MARK: - Globe / Plane Stage

    private var canvasStage: some View {
        ZStack {
            AgentGraphCanvasView(
                model: model,
                onTap: { element, size in
                    canvasSize = size
                    if let element {
                        open(element, size: size)
                    } else {
                        dismissPopover()
                    }
                },
                contextActions: AgentGraphContextActions(
                    inspect: { element, size in
                        canvasSize = size
                        open(element, size: size)
                    },
                    edit: { element in
                        presentEditor(for: element)
                    },
                    addRelationshipFrom: { sourceID in
                        openNewRelationship(source: sourceID)
                    },
                    delete: { element in
                        requestDelete(for: element)
                    }
                )
            )
            .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
            .popover(item: popoverBinding, attachmentAnchor: .rect(.rect(popoverAnchor)), arrowEdge: .bottom) { element in
                inspectorPopover(for: element)
            }

            if entities.isEmpty && !loading {
                ContentUnavailableView {
                    Label("No Entities Yet", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("Add an entity, then connect it to others with relationships.")
                } actions: {
                    Button("Add Entity") { editor = Editor(id: UUID()) }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.isLaidOut {
                ProgressView("Arranging Graph…")
                    .padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }

            if !entities.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    if let selection = model.selection {
                        AgentGraphFilterBar(
                            model: model,
                            selection: selection,
                            expanded: $filterExpanded,
                            onClear: { query = "" }
                        )
                    }
                    AgentGraphViewModePicker(model: model)
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

                AgentGraphCameraButtons(model: model)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }

    // MARK: - Popover Inspection

    private var popoverBinding: Binding<AgentGraphElementRef?> {
        Binding(
            get: { popover },
            set: { next in
                let closing = popover
                popover = next
                if next == nil, let closing, model.inspected == closing {
                    model.inspected = nil
                }
            }
        )
    }

    private var popoverAnchor: CGRect {
        guard let element = popover ?? model.inspected,
              let point = model.screenPoint(of: element, in: canvasSize) else {
            return CGRect(x: canvasSize.width / 2, y: canvasSize.height / 2, width: 1, height: 1)
        }
        return CGRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20)
    }

    private func open(_ element: AgentGraphElementRef, size: CGSize) {
        popoverTask?.cancel()
        popover = nil
        model.inspected = element
        let targetSize = size == .zero ? canvasSize : size
        model.focus(on: element, anchor: .zero, in: targetSize, reduceMotion: reduceMotion)
        if reduceMotion {
            popover = element
        } else {
            popoverTask = Task {
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, model.inspected == element else { return }
                popover = element
            }
        }
    }

    private func dismissPopover() {
        popoverTask?.cancel()
        popover = nil
        model.inspected = nil
    }

    private func inspectorPopover(for element: AgentGraphElementRef) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(element.kindTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button(element.editLabel, systemImage: "pencil") {
                        presentEditor(for: element)
                    }
                    if case .entity(let id) = element {
                        Button("Add Relationship From Here…", systemImage: "point.3.connected.trianglepath.dotted") {
                            openNewRelationship(source: id)
                        }
                    }
                    Divider()
                    Button(element.deleteLabel, systemImage: "trash", role: .destructive) {
                        requestDelete(for: element)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Actions")
                .accessibilityIdentifier("agent-graph-inspector-actions")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                AgentGraphInspectorContent(
                    model: model,
                    element: element,
                    onOpen: { next in open(next, size: canvasSize) },
                    onAddRelationship: { sourceID in openNewRelationship(source: sourceID) }
                )
                .padding(14)
            }
        }
        .frame(width: 340, height: 340)
    }

    // MARK: - Actions & Persistence

    private func openNewRelationship(source: UUID?) {
        guard let resolvedSource = source ?? entities.first?.id else { return }
        let target = entities.first { $0.id != resolvedSource }?.id ?? resolvedSource
        dismissPopover()
        editor = Editor(id: UUID(), source: resolvedSource, target: target)
    }

    private func presentEditor(for element: AgentGraphElementRef) {
        dismissPopover()
        switch element {
        case .entity(let id):
            guard let entity = model.entity(id) else { return }
            editor = Editor(id: entity.id, label: entity.name)
        case .relationship(let id):
            guard let link = model.relationship(id) else { return }
            editor = Editor(id: link.id, label: link.label, source: link.source, target: link.target)
        }
    }

    private func requestDelete(for element: AgentGraphElementRef) {
        dismissPopover()
        switch element {
        case .entity(let id):
            deletion = .deleteEntity(id)
        case .relationship(let id):
            deletion = .deleteRelationship(id)
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let loaded = try await store.read(scope: scope, in: directory)
            model.adopt(loaded)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save(_ change: AgentMemoryGraph.Change) {
        editor = nil
        saving = true
        Task {
            defer { saving = false }
            do {
                let updated = try await store.apply(change, scope: scope, in: directory)
                model.adopt(updated)
                if case .saveEntity(let entity) = change {
                    query = ""
                    model.inspected = .entity(entity.id)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: - Dedicated Editor Sheet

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
                        Button("Save") { save(editor) }
                            .keyboardShortcut(.defaultAction)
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

// MARK: - Inspector Content

private struct AgentGraphInspectorContent: View {
    let model: AgentGraphSceneModel
    let element: AgentGraphElementRef
    let onOpen: (AgentGraphElementRef) -> Void
    let onAddRelationship: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch element {
            case .entity(let id):
                if let entity = model.entity(id) {
                    entityContent(entity)
                } else {
                    gone
                }
            case .relationship(let id):
                if let link = model.relationship(id) {
                    relationshipContent(link)
                } else {
                    gone
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("agent-graph-inspector")
    }

    private var gone: some View {
        ContentUnavailableView("No Longer in This Graph", systemImage: "questionmark.circle")
    }

    @ViewBuilder
    private func entityContent(_ entity: AgentMemoryGraph.Entity) -> some View {
        let links = model.graph.relationships.filter { $0.source == entity.id || $0.target == entity.id }
        HStack(spacing: 10) {
            Circle()
                .fill(AgentGraphPalette.color(for: entity))
                .frame(width: 12, height: 12)
            Text(entity.name)
                .font(.title3.weight(.semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }

        VStack(alignment: .leading, spacing: 8) {
            Text("Connections (\(links.count))")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                if links.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No relationships yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Add Relationship", systemImage: "point.3.connected.trianglepath.dotted") {
                            onAddRelationship(entity.id)
                        }
                        .controlSize(.small)
                    }
                } else {
                    ForEach(links.prefix(50)) { link in
                        let other = link.source == entity.id ? link.target : link.source
                        Button {
                            onOpen(.relationship(link.id))
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: link.source == entity.id ? "arrow.up.right" : "arrow.down.left")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.tint)
                                    .frame(width: 28, height: 28)
                                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.entity(other)?.name ?? other.uuidString)
                                        .font(.body.weight(.medium))
                                        .lineLimit(2)
                                    Text(link.label)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if links.count > 50 {
                        Text("And \(links.count - 50) more")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder
    private func relationshipContent(_ link: AgentMemoryGraph.Relationship) -> some View {
        Text(link.label)
            .font(.title3.weight(.semibold))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)

        VStack(alignment: .leading, spacing: 8) {
            Text("Direction")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                endpointButton(link.source)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                endpointButton(link.target)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func endpointButton(_ id: UUID) -> some View {
        Button(model.entity(id)?.name ?? id.uuidString) {
            onOpen(.entity(id))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .lineLimit(1)
    }
}

// MARK: - Elements Sheet

private struct AgentGraphElementsSheet: View {
    let model: AgentGraphSceneModel
    let onOpen: (AgentGraphElementRef) -> Void
    let onEdit: (AgentGraphElementRef) -> Void
    let onDelete: (AgentGraphElementRef) -> Void

    @State private var search = ""
    @State private var showsRelationships = false
    @Environment(\.dismiss) private var dismiss

    private var matchingEntities: [AgentMemoryGraph.Entity] {
        let sorted = model.graph.entities.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !search.isEmpty else { return sorted }
        return sorted.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    private var matchingRelationships: [AgentMemoryGraph.Relationship] {
        let sorted = model.graph.relationships.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        guard !search.isEmpty else { return sorted }
        return sorted.filter { link in
            link.label.localizedCaseInsensitiveContains(search)
                || (model.entity(link.source)?.name.localizedCaseInsensitiveContains(search) ?? false)
                || (model.entity(link.target)?.name.localizedCaseInsensitiveContains(search) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if showsRelationships {
                    ForEach(matchingRelationships) { link in
                        let sourceName = model.entity(link.source)?.name ?? link.source.uuidString
                        let targetName = model.entity(link.target)?.name ?? link.target.uuidString
                        row(
                            title: link.label,
                            detail: "\(sourceName) → \(targetName)",
                            tint: nil,
                            element: .relationship(link.id)
                        )
                    }
                } else {
                    ForEach(matchingEntities) { entity in
                        let count = model.graph.relationships.filter { $0.source == entity.id || $0.target == entity.id }.count
                        row(
                            title: entity.name,
                            detail: count == 1 ? String(localized: "1 relationship") : String(localized: "\(count) relationships"),
                            tint: AgentGraphPalette.color(for: entity),
                            element: .entity(entity.id)
                        )
                    }
                }
            }
            .overlay {
                if showsRelationships ? matchingRelationships.isEmpty : matchingEntities.isEmpty {
                    ContentUnavailableView(
                        search.isEmpty ? "Nothing Here Yet" : "No Matches",
                        systemImage: "circle.grid.cross"
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .safeAreaInset(edge: .top) {
                Picker("Elements", selection: $showsRelationships) {
                    Text("Entities (\(model.graph.entities.count))").tag(false)
                    Text("Relationships (\(model.graph.relationships.count))").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .accessibilityIdentifier("agent-graph-elements-kind")
            }
            .searchable(text: $search)
            .navigationTitle("Elements")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .frame(minWidth: 440, minHeight: 420, maxHeight: .infinity)
    }

    private func row(title: String, detail: String, tint: Color?, element: AgentGraphElementRef) -> some View {
        Button {
            dismiss()
            onOpen(element)
        } label: {
            HStack(spacing: 10) {
                if let tint {
                    Circle()
                        .fill(tint)
                        .frame(width: 10, height: 10)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(element.editLabel, systemImage: "pencil") {
                dismiss()
                onEdit(element)
            }
            Button(element.deleteLabel, systemImage: "trash", role: .destructive) {
                dismiss()
                onDelete(element)
            }
        }
        .accessibilityIdentifier("agent-graph-element-\(element.id)")
    }
}

private extension AgentGraphElementRef {
    var kindTitle: LocalizedStringKey {
        switch self {
        case .entity: "Entity"
        case .relationship: "Relationship"
        }
    }

    var editLabel: LocalizedStringKey {
        switch self {
        case .entity: "Rename Entity…"
        case .relationship: "Edit Relationship…"
        }
    }

    var deleteLabel: LocalizedStringKey {
        switch self {
        case .entity: "Delete Entity…"
        case .relationship: "Delete Relationship…"
        }
    }
}

// MARK: - Previews

#if DEBUG
private enum AgentGraphPreviewData {
    static let sample: AgentMemoryGraph = {
        var graph = AgentMemoryGraph()
        let rxcode = AgentMemoryGraph.Entity(id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!, name: "RxCode")
        let claude = AgentMemoryGraph.Entity(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, name: "Claude Code")
        let codex = AgentMemoryGraph.Entity(id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!, name: "Codex")
        let acp = AgentMemoryGraph.Entity(id: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!, name: "ACP Runtime")
        let memory = AgentMemoryGraph.Entity(id: UUID(uuidString: "55555555-5555-5555-5555-555555555555")!, name: "Graph Memory")
        let sync = AgentMemoryGraph.Entity(id: UUID(uuidString: "66666666-6666-6666-6666-666666666666")!, name: "Mobile Sync")
        let flowcy = AgentMemoryGraph.Entity(id: UUID(uuidString: "77777777-7777-7777-7777-777777777777")!, name: "Flowcy Cloud")
        let mcp = AgentMemoryGraph.Entity(id: UUID(uuidString: "88888888-8888-8888-8888-888888888888")!, name: "IDE MCP Server")
        let worktree = AgentMemoryGraph.Entity(id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!, name: "Git Worktrees")
        let release = AgentMemoryGraph.Entity(id: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!, name: "Release Pipeline")

        for entity in [rxcode, claude, codex, acp, memory, sync, flowcy, mcp, worktree, release] {
            try? graph.apply(.saveEntity(entity))
        }

        let links: [(AgentMemoryGraph.Entity, AgentMemoryGraph.Entity, String)] = [
            (rxcode, claude, "runs"),
            (rxcode, codex, "runs"),
            (rxcode, acp, "connects to"),
            (rxcode, memory, "stores"),
            (rxcode, sync, "pairs via"),
            (sync, flowcy, "relays through"),
            (claude, mcp, "queries"),
            (codex, mcp, "queries"),
            (mcp, memory, "reads & writes"),
            (rxcode, worktree, "isolates"),
            (worktree, release, "feeds"),
            (memory, flowcy, "syncs with"),
        ]
        for (source, target, label) in links {
            try? graph.apply(.saveRelationship(.init(id: UUID(), source: source.id, target: target.id, label: label)))
        }
        return graph
    }()
}

#Preview("3D Globe") {
    AgentGraphMemoryView(previewGraph: AgentGraphPreviewData.sample, mode: .globe)
        .frame(width: 900, height: 620)
}

#Preview("2D Plane") {
    AgentGraphMemoryView(previewGraph: AgentGraphPreviewData.sample, mode: .plane)
        .frame(width: 900, height: 620)
}
#endif
