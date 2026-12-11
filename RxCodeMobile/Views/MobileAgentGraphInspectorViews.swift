import RxCodeCore
import SwiftUI

// MARK: - Inspector & Elements Sheet

struct MobileAgentGraphInspectorContent: View {
    let model: MobileAgentGraphSceneModel
    let element: AgentGraphElementRef
    let onOpen: (AgentGraphElementRef) -> Void
    let onAddRelationship: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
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
    }

    private var gone: some View {
        ContentUnavailableView("No Longer in This Graph", systemImage: "questionmark.circle")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func entityContent(_ entity: AgentMemoryGraph.Entity) -> some View {
        let links = model.graph.relationships.filter { $0.source == entity.id || $0.target == entity.id }
        HStack(spacing: 10) {
            Circle()
                .fill(MobileAgentGraphPalette.color(for: entity))
                .frame(width: 12, height: 12)
            Text(entity.name)
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }

        VStack(alignment: .leading, spacing: 8) {
            Text("Connections (\(links.count))")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                if links.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("No relationships yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Add Relationship", systemImage: "point.3.connected.trianglepath.dotted") {
                            onAddRelationship(entity.id)
                        }
                        .buttonStyle(.bordered)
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
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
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
            .font(.title2.weight(.semibold))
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

struct MobileAgentGraphElementsSheet: View {
    let model: MobileAgentGraphSceneModel
    let onOpen: (AgentGraphElementRef) -> Void
    let onFilter: (String) -> Void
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
                if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        Button {
                            MobileHaptics.buttonTap()
                            onFilter(search)
                            dismiss()
                        } label: {
                            Label("Filter Graph by “\(search)”", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                }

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
                            tint: MobileAgentGraphPalette.color(for: entity),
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
                .onChange(of: showsRelationships) { _, _ in MobileHaptics.buttonTap() }
            }
            .searchable(text: $search, prompt: "Find Entities or Relationships")
            .navigationTitle("Elements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        MobileHaptics.buttonTap()
                        dismiss()
                    }
                }
            }
        }
    }

    private func row(title: String, detail: String, tint: Color?, element: AgentGraphElementRef) -> some View {
        Button {
            MobileHaptics.buttonTap()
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
        .swipeActions(edge: .trailing) {
            Button("Delete", role: .destructive) {
                MobileHaptics.attentionNeeded()
                dismiss()
                onDelete(element)
            }
            Button("Edit") {
                MobileHaptics.buttonTap()
                dismiss()
                onEdit(element)
            }
            .tint(.blue)
        }
    }
}

extension AgentGraphElementRef {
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
