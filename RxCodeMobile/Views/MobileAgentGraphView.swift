import RxCodeCore
import RxCodeSync
import SwiftUI

/// Interactive 3D globe & 2D plane Graph DB memory view for iPhone and iPad.
struct MobileAgentGraphMemoryView: View {
    private struct Editor: Identifiable {
        let id: UUID
        var label = ""
        var source: UUID?
        var target: UUID?

        var isRelationship: Bool { source != nil }
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let agentID: UUID
    @Binding var project: UUID?

    @State private var model = MobileAgentGraphSceneModel()
    @State private var canvasSize: CGSize = .zero
    @State private var popover: AgentGraphElementRef?
    @State private var showsCompactInspector = false
    @State private var popoverTask: Task<Void, Never>?
    @State private var filterExpanded = true
    @State private var showsElements = false
    @State private var editor: Editor?
    @State private var deletion: AgentMemoryGraph.Change?
    @State private var error: String?
    @State private var loading = true
    @State private var saving = false

    private var projectID: UUID { project ?? agentID }

    private var scopeOptions: [AgentResultPayload.MemoryScopeOption] {
        var options = [AgentResultPayload.MemoryScopeOption(id: agentID, name: String(localized: "Agent Memory"))]
        options += state.projects
            .filter { $0.id != agentID }
            .map { AgentResultPayload.MemoryScopeOption(id: $0.id, name: $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return options
    }

    private var activeScopeName: String {
        scopeOptions.first(where: { $0.id == projectID })?.name ?? String(localized: "Agent Memory")
    }

    private var entities: [AgentMemoryGraph.Entity] {
        model.graph.entities.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var usesPopoverInspector: Bool {
        sizeClass != .compact
    }

    var body: some View {
        Group {
            if !state.isPaired {
                ContentUnavailableView(
                    "Connect to Mac",
                    systemImage: "laptopcomputer.slash",
                    description: Text("Pair with RxCode on your Mac to view and edit Graph DB memory.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    controlBar
                    Divider()
                    canvasStage
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .disabled(saving)
                .task(id: "\(state.isPaired)-\(projectID.uuidString)") {
                    guard state.isPaired else { return }
                    await reload()
                }
                .onChange(of: model.inspected) { _, inspected in
                    if inspected == nil {
                        popoverTask?.cancel()
                        popover = nil
                        showsCompactInspector = false
                    }
                }
                .sheet(isPresented: $showsCompactInspector, onDismiss: {
                    model.inspected = nil
                }) {
                    compactInspectorSheet
                }
                .sheet(item: $editor) { item in
                    MobileAgentGraphEditorSheet(editor: item, entities: entities) { saved in
                        if let source = saved.source, let target = saved.target {
                            save(.saveRelationship(.init(id: saved.id, source: source, target: target, label: saved.label)))
                        } else {
                            save(.saveEntity(.init(id: saved.id, name: saved.label)))
                        }
                    }
                }
                .sheet(isPresented: $showsElements) {
                    MobileAgentGraphElementsSheet(
                        model: model,
                        onOpen: { element in
                            Task {
                                try? await Task.sleep(for: .milliseconds(250))
                                open(element, size: canvasSize)
                            }
                        },
                        onFilter: { query in
                            model.applyFilter(query: query)
                        },
                        onEdit: { element in
                            Task {
                                try? await Task.sleep(for: .milliseconds(250))
                                presentEditor(for: element)
                            }
                        },
                        onDelete: { element in
                            Task {
                                try? await Task.sleep(for: .milliseconds(250))
                                requestDelete(for: element)
                            }
                        }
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
                    if saving || (loading && entities.isEmpty) {
                        ProgressView(saving ? "Saving Graph…" : "Loading Graph…")
                            .padding(16)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
        }
    }

    // MARK: - Top Controls

    private var controlBar: some View {
        HStack(spacing: 8) {
            if scopeOptions.count > 1 {
                Menu {
                    ForEach(scopeOptions) { option in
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

            Button {
                MobileHaptics.buttonTap()
                dismissInspector()
                showsElements = true
            } label: {
                Image(systemName: "list.bullet")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(entities.isEmpty)
            .accessibilityLabel("Elements")
            .accessibilityIdentifier("mobile-graph-elements")

            Menu {
                Button("Add Entity", systemImage: "circle.badge.plus") {
                    MobileHaptics.buttonTap()
                    dismissInspector()
                    editor = Editor(id: UUID())
                }
                Button("Add Relationship", systemImage: "point.3.connected.trianglepath.dotted") {
                    MobileHaptics.buttonTap()
                    openNewRelationship(source: selectedEntityID)
                }
                .disabled(entities.isEmpty)
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Add")
            .accessibilityIdentifier("mobile-graph-add")

            Button {
                MobileHaptics.buttonTap()
                Task { await reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(loading || saving)
            .accessibilityLabel("Refresh")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var selectedEntityID: UUID? {
        if case .entity(let id)? = model.inspected { return id }
        return entities.first?.id
    }

    // MARK: - Globe / Plane Canvas Stage

    private var canvasStage: some View {
        ZStack {
            MobileAgentGraphCanvasView(model: model) { element, size in
                canvasSize = size
                if let element {
                    MobileHaptics.buttonTap()
                    open(element, size: size)
                } else {
                    dismissInspector()
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
            .popover(item: popoverBinding, attachmentAnchor: .rect(.rect(popoverAnchor)), arrowEdge: .bottom) { element in
                regularInspectorPopover(for: element)
            }

            if entities.isEmpty && !loading {
                ContentUnavailableView {
                    Label("No Entities Yet", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("Add an entity, then connect it to others with relationships.")
                } actions: {
                    Button("Add Entity") {
                        MobileHaptics.buttonTap()
                        editor = Editor(id: UUID())
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.isLaidOut && !entities.isEmpty {
                ProgressView("Arranging Graph…")
                    .padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }

            if !entities.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if let selection = model.selection {
                        filterCard(selection)
                    }
                    HStack(spacing: 10) {
                        Picker("View", selection: $model.mode) {
                            Text(verbatim: "3D").tag(AgentGraphViewMode.globe)
                            Text(verbatim: "2D").tag(AgentGraphViewMode.plane)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .onChange(of: model.mode) { _, _ in MobileHaptics.buttonTap() }
                        .accessibilityIdentifier("mobile-graph-view-mode")

                        if model.mode == .globe {
                            Toggle(isOn: $model.autoRotate) {
                                Label("Auto-Rotate", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                            }
                            .toggleStyle(.button)
                            .labelStyle(.iconOnly)
                            .onChange(of: model.autoRotate) { _, _ in MobileHaptics.buttonTap() }
                            .accessibilityIdentifier("mobile-graph-auto-rotate")
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

                VStack(spacing: 0) {
                    cameraButton("Zoom In", systemImage: "plus") {
                        model.animateCamera(to: model.camera.zoomed(by: 1.5), duration: 0.2)
                    }
                    Divider().frame(width: 28)
                    cameraButton("Zoom Out", systemImage: "minus") {
                        model.animateCamera(to: model.camera.zoomed(by: 1 / 1.5), duration: 0.2)
                    }
                    Divider().frame(width: 28)
                    cameraButton("Reset View", systemImage: "arrow.counterclockwise") {
                        model.resetCamera()
                    }
                }
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }

    private func cameraButton(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            MobileHaptics.buttonTap()
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func filterCard(_ selection: AgentGraphSelection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                MobileHaptics.buttonTap()
                withAnimation(.easeInOut(duration: 0.2)) { filterExpanded.toggle() }
            } label: {
                HStack {
                    Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                    Spacer(minLength: 0)
                    Image(systemName: filterExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .font(.subheadline.weight(.semibold))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if filterExpanded {
                Text("\(selection.entityIDs.count) entities, \(selection.relationshipIDs.count) relationships")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Divider()
                Picker(
                    "Show",
                    selection: Binding(
                        get: { selection.mode },
                        set: {
                            MobileHaptics.buttonTap()
                            model.setSelectionMode($0)
                        }
                    )
                ) {
                    Text("Highlight").tag(AgentGraphSelectionMode.highlight)
                    Text("Only").tag(AgentGraphSelectionMode.isolate)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button("Clear Filter") {
                    MobileHaptics.buttonTap()
                    model.applyFilter(query: "")
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: filterExpanded ? 210 : 112)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Inspector Presentation (Half Sheet on iPhone, Popover on iPad)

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
        if usesPopoverInspector {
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
        } else {
            // Keep the focused node visible in the upper half above the half sheet.
            model.focus(on: element, anchor: CGSize(width: 0, height: -targetSize.height * 0.25), in: targetSize, reduceMotion: reduceMotion)
            showsCompactInspector = true
        }
    }

    private func dismissInspector() {
        popoverTask?.cancel()
        popover = nil
        showsCompactInspector = false
        model.inspected = nil
    }

    private func regularInspectorPopover(for element: AgentGraphElementRef) -> some View {
        NavigationStack {
            ScrollView {
                MobileAgentGraphInspectorContent(
                    model: model,
                    element: element,
                    onOpen: { next in
                        MobileHaptics.buttonTap()
                        open(next, size: canvasSize)
                    },
                    onAddRelationship: { sourceID in
                        MobileHaptics.buttonTap()
                        presentAfterInspector { openNewRelationship(source: sourceID) }
                    }
                )
                .padding()
            }
            .navigationTitle(element.kindTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { inspectorActionsToolbar(for: element) }
        }
        .frame(width: 360)
        .frame(minHeight: 0, idealHeight: 380, maxHeight: 400)
        .presentationCompactAdaptation(.popover)
    }

    @ViewBuilder
    private var compactInspectorSheet: some View {
        NavigationStack {
            ScrollView {
                if let element = model.inspected {
                    MobileAgentGraphInspectorContent(
                        model: model,
                        element: element,
                        onOpen: { next in
                            MobileHaptics.buttonTap()
                            open(next, size: canvasSize)
                        },
                        onAddRelationship: { sourceID in
                            MobileHaptics.buttonTap()
                            presentAfterInspector { openNewRelationship(source: sourceID) }
                        }
                    )
                    .padding()
                }
            }
            .navigationTitle(model.inspected?.kindTitle ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") {
                        MobileHaptics.buttonTap()
                        dismissInspector()
                    }
                }
                if let element = model.inspected {
                    inspectorActionsToolbar(for: element)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
    }

    @ToolbarContentBuilder
    private func inspectorActionsToolbar(for element: AgentGraphElementRef) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button(element.editLabel, systemImage: "pencil") {
                    MobileHaptics.buttonTap()
                    presentAfterInspector { presentEditor(for: element) }
                }
                if case .entity(let id) = element {
                    Button("Add Relationship From Here…", systemImage: "point.3.connected.trianglepath.dotted") {
                        MobileHaptics.buttonTap()
                        presentAfterInspector { openNewRelationship(source: id) }
                    }
                }
                Divider()
                Button(element.deleteLabel, systemImage: "trash", role: .destructive) {
                    MobileHaptics.attentionNeeded()
                    presentAfterInspector { requestDelete(for: element) }
                }
            } label: {
                Label("Actions", systemImage: "ellipsis.circle")
            }
        }
    }

    /// Dismisses the active popover or half sheet before presenting another modal on iOS.
    private func presentAfterInspector(_ action: @escaping () -> Void) {
        dismissInspector()
        Task {
            try? await Task.sleep(for: .milliseconds(320))
            action()
        }
    }

    // MARK: - Actions & Sync

    private func openNewRelationship(source: UUID?) {
        guard let resolvedSource = source ?? entities.first?.id else { return }
        let target = entities.first { $0.id != resolvedSource }?.id ?? resolvedSource
        editor = Editor(id: UUID(), source: resolvedSource, target: target)
    }

    private func presentEditor(for element: AgentGraphElementRef) {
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
        switch element {
        case .entity(let id): deletion = .deleteEntity(id)
        case .relationship(let id): deletion = .deleteRelationship(id)
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let response = try await state.performAgentRequest(
                AgentRequestPayload(operation: .memoryReadGraph, agentID: agentID, memoryProjectID: projectID)
            )
            model.adopt(response.memoryGraph ?? AgentMemoryGraph())
        } catch {
            self.error = error.localizedDescription
            MobileHaptics.connectionError()
        }
    }

    private func save(_ change: AgentMemoryGraph.Change) {
        editor = nil
        saving = true
        Task {
            defer { saving = false }
            do {
                let response = try await state.performAgentRequest(
                    AgentRequestPayload(
                        operation: .memoryApplyGraph,
                        agentID: agentID,
                        memoryProjectID: projectID,
                        graphChange: change
                    )
                )
                model.adopt(response.memoryGraph ?? AgentMemoryGraph())
                MobileHaptics.connected()
            } catch {
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }

    // MARK: - Dedicated Editor Sheet

    private struct MobileAgentGraphEditorSheet: View {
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
