import RxCodeCore
import SwiftUI

struct AgentGraphInspectorContent: View {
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
