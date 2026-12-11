import RxCodeCore
import SwiftUI

// MARK: - Floating Canvas Controls

/// 3D globe / 2D plane toggle + Auto-Rotate toggle floating over the canvas.
struct AgentGraphViewModePicker: View {
    @Bindable var model: AgentGraphSceneModel

    var body: some View {
        HStack(spacing: 10) {
            Picker("View", selection: $model.mode) {
                Text(verbatim: "3D").tag(AgentGraphViewMode.globe)
                Text(verbatim: "2D").tag(AgentGraphViewMode.plane)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("agent-graph-view-mode")

            if model.mode == .globe {
                Toggle(isOn: $model.autoRotate) {
                    Label("Auto-Rotate", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help(model.autoRotate ? "Turn off auto-rotate" : "Turn on auto-rotate")
                .accessibilityIdentifier("agent-graph-auto-rotate")
            }
        }
    }
}

/// Vertical glass camera buttons (+, -, reset) floating at the bottom-trailing corner.
struct AgentGraphCameraButtons: View {
    let model: AgentGraphSceneModel

    var body: some View {
        VStack(spacing: 0) {
            cameraButton("Zoom In", systemImage: "plus", identifier: "agent-graph-zoom-in") {
                model.animateCamera(to: model.camera.zoomed(by: 1.5), duration: 0.2)
            }
            Divider().frame(width: 28)
            cameraButton("Zoom Out", systemImage: "minus", identifier: "agent-graph-zoom-out") {
                model.animateCamera(to: model.camera.zoomed(by: 1 / 1.5), duration: 0.2)
            }
            Divider().frame(width: 28)
            cameraButton("Reset View", systemImage: "arrow.counterclockwise", identifier: "agent-graph-reset-view") {
                model.resetCamera()
            }
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func cameraButton(
        _ title: LocalizedStringKey,
        systemImage: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

/// Floating filter summary & Highlight/Only control matching summary-chip-ios's GraphQueryBar.
struct AgentGraphFilterBar: View {
    let model: AgentGraphSceneModel
    let selection: AgentGraphSelection
    @Binding var expanded: Bool
    let onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack {
                    Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .font(.subheadline.weight(.semibold))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-graph-filter-disclosure")

            if expanded {
                Text("\(selection.entityIDs.count) entities, \(selection.relationshipIDs.count) relationships")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .accessibilityIdentifier("agent-graph-filter-count")

                Divider()

                HStack(spacing: 10) {
                    Text("Show")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker(
                        "Show",
                        selection: Binding(
                            get: { selection.mode },
                            set: { model.setSelectionMode($0) }
                        )
                    ) {
                        Text("Highlight").tag(AgentGraphSelectionMode.highlight)
                        Text("Only").tag(AgentGraphSelectionMode.isolate)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("agent-graph-filter-mode")
                }

                Button("Clear Filter", action: onClear)
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("agent-graph-filter-clear")
            }
        }
        .padding(12)
        .frame(width: expanded ? 228 : 120)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
