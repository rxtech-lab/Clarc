import RxCodeCore
import RxCodeDesignKit
import SwiftUI

struct DesignStudioWindowValue: Codable, Hashable {
    let workspaceID: String
    let planID: UUID
}

/// The mock UI preview shown where the agent placed the plan's design studio block.
struct DesignStudioCard: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow
    let room: CodingPlanRoom
    let cwd: String
    let editable: Bool

    var body: some View {
        PlanVisualCard(kind: .designStudio) {
            VStack(alignment: .leading, spacing: 10) {
                if let version = room.designVersions.last {
                    screens(version)
                    HStack(spacing: 8) {
                        Text("v\(version.number)")
                        Text("\(version.mock.screens.count) screens")
                        Text("\(room.designComments.filter { $0.status == .open }.count) open comments")
                        if let id = room.plan.approvedDesignVersionID, let approved = room.designVersions.first(where: { $0.id == id }) {
                            Label("Approved v\(approved.number)", systemImage: "checkmark.seal").foregroundStyle(.green)
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                } else {
                    placeholder.frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                }
                if let label = room.designSimulatorStatus.label { Text(label).font(.caption).foregroundStyle(.secondary) }
                if room.designVersions.last != nil, let error = room.designError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption)
                }
            }
        } actions: {
            if editable, room.designVersions.isEmpty, room.designRunID == nil, room.runID == nil {
                Button(room.designError == nil ? "Draft with Agent" : "Try Again") { app.generateDesign(room: room, cwd: cwd) }
                    .disabled(!room.canRunDesign)
                    .accessibilityIdentifier("coding-plan-draft-design")
            }
            Button("Open Design Studio", action: open).accessibilityIdentifier("open-design-studio")
        }
        .overlay(alignment: .bottom) {
            if let progress = room.designProgress { PlanStudioProgress(label: progress) { app.stopDesign(room) } }
        }
        .onAppear { app.loadDesigns(room) }
    }

    private func open() {
        openWindow(id: "design-studio-window", value: DesignStudioWindowValue(workspaceID: app.activeWorkspace.id, planID: room.plan.id))
    }

    private func screens(_ version: DesignVersion) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(version.mock.screens) { screen in
                    VStack(spacing: 6) {
                        DesignScreenThumbnail(mock: version.mock, screenID: screen.id, height: 280)
                        Text(screen.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .contentShape(.rect)
                    .onTapGesture(perform: open)
                }
            }
            .padding(.bottom, 4)
        }
        .id(version.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("design-studio-preview")
    }

    @ViewBuilder private var placeholder: some View {
        if room.designProgress != nil {
            Color.clear
        } else if let error = room.designError {
            Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled)
        } else if room.plan.nextStep != nil {
            Text("The agent drafts this when the debate finishes.").foregroundStyle(.secondary)
        } else {
            Text("There is no mock UI yet. Ask the agent for a draft, or open the studio and start from a blank screen.").foregroundStyle(.secondary)
        }
    }
}
