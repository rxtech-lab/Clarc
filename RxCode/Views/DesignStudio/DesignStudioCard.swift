import SwiftUI
import RxCodeCore

struct DesignStudioWindowValue: Codable, Hashable {
    let workspaceID: String
    let planID: UUID
}

struct DesignStudioCard: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow
    let room: CodingPlanRoom
    let cwd: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Design Studio", systemImage: "rectangle.3.group").font(.headline)
                Spacer()
                if let id = room.plan.approvedDesignVersionID, let version = room.designVersions.first(where: { $0.id == id }) {
                    Label("Approved v\(version.number)", systemImage: "checkmark.seal").foregroundStyle(.green).font(.caption)
                }
            }
            if let version = room.designVersions.last {
                HStack(spacing: 8) {
                    Text("v\(version.number)")
                    Text("\(version.mock.screens.count) screens")
                    Text("\(room.designComments.filter { $0.status == .open }.count) open comments")
                }.font(.caption).foregroundStyle(.secondary)
            }
            if let progress = room.designProgress { HStack { ProgressView().controlSize(.small); Text(progress) }.font(.callout) }
            if let label = room.designSimulatorStatus.label { Text(label).font(.caption).foregroundStyle(.secondary) }
            if room.designError != nil { Label("Design needs attention", systemImage: "exclamationmark.triangle").font(.caption) }
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack(alignment: .leading) { buttons }
            }
        }
        .padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .onAppear { app.loadDesigns(room) }
    }

    @ViewBuilder private var buttons: some View {
        Button("Create Mock UI") { app.generateDesign(room: room, cwd: cwd) }
            .disabled(!room.canRunDesign).help(room.canRunDesign ? "Draw screens from this plan" : "Wait for the current turn to finish")
        Button("Open Design Studio") {
            openWindow(id: "design-studio-window", value: DesignStudioWindowValue(workspaceID: app.activeWorkspace.id, planID: room.plan.id))
        }
        .accessibilityIdentifier("open-design-studio")
    }
}

