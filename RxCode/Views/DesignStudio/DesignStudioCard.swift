import AppKit
import RxCodeCore
import RxCodeDesignKit
import SwiftUI

struct DesignStudioWindowValue: Codable, Hashable {
    let workspaceID: String
    let planID: UUID
}

/// The design preview shown where the agent placed the plan's design studio block.
struct DesignStudioCard: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow
    let room: CodingPlanRoom
    let cwd: String
    let editable: Bool
    @State private var showingPlatformPicker = false
    @State private var error: String?

    private var needsPlatformChoice: Bool {
        room.designVersions.isEmpty && room.plan.designPlatform == nil
    }

    var body: some View {
        PlanVisualCard(kind: .designStudio) {
            VStack(alignment: .leading, spacing: 10) {
                if let version = room.designVersions.last {
                    if let web = version.web {
                        webPreview(version: version, web: web)
                        HStack(spacing: 8) {
                            Text("v\(version.number)")
                            Text(web.routes.count == 1 ? "1 page" : "\(web.routes.count) pages")
                            Text("\(room.designComments.filter { $0.status == .open }.count) open comments")
                            if let id = room.plan.approvedDesignVersionID, let approved = room.designVersions.first(where: { $0.id == id }) {
                                Label("Approved v\(approved.number)", systemImage: "checkmark.seal").foregroundStyle(.green)
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    } else if let mock = version.mock {
                        screens(version, mock: mock)
                        HStack(spacing: 8) {
                            Text("v\(version.number)")
                            Text("\(mock.screens.count) screens")
                            Text("\(room.designComments.filter { $0.status == .open }.count) open comments")
                            if let id = room.plan.approvedDesignVersionID, let approved = room.designVersions.first(where: { $0.id == id }) {
                                Label("Approved v\(approved.number)", systemImage: "checkmark.seal").foregroundStyle(.green)
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    placeholder.frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                }
                if room.resolvedDesignPlatform != .web, room.resolvedDesignPlatform != .macOS,
                   let label = room.designSimulatorStatus.label {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                }
                if room.designVersions.last != nil, let error = room.designError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption)
                }
            }
        } actions: {
            if editable, room.designVersions.isEmpty, room.designRunID == nil, room.runID == nil {
                if needsPlatformChoice {
                    Button("Choose Platform") { showingPlatformPicker = true }
                        .disabled(!room.canRunDesign)
                        .accessibilityIdentifier("coding-plan-draft-design")
                } else if room.designError != nil {
                    Button("Retry") { app.retryDesign(room: room, cwd: cwd) }
                        .disabled(!room.canRunDesign)
                        .accessibilityIdentifier("coding-plan-draft-design")
                } else {
                    Button("Draft with Agent") { app.generateDesign(room: room, cwd: cwd) }
                        .disabled(!room.canRunDesign)
                        .accessibilityIdentifier("coding-plan-draft-design")
                }
            }
            Button("Open Design Studio", action: open).accessibilityIdentifier("open-design-studio")
        }
        .overlay(alignment: .bottom) {
            if let progress = room.designProgress { PlanStudioProgress(label: progress) { app.stopDesign(room) } }
        }
        .onAppear { app.loadDesigns(room) }
        .sheet(isPresented: $showingPlatformPicker) {
            DesignPlatformPickerSheet(mode: .draftWithAgent) { platform in
                do {
                    _ = try app.confirmDesignPlatform(platform, mode: .draftWithAgent, room: room, cwd: cwd, openStudio: open)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
        .planningError($error)
    }

    private func open() {
        openWindow(id: "design-studio-window", value: DesignStudioWindowValue(workspaceID: app.activeWorkspace.id, planID: room.plan.id))
    }

    private func screens(_ version: DesignVersion, mock: DesignMock) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(mock.screens) { screen in
                    VStack(spacing: 6) {
                        DesignScreenThumbnail(mock: mock, screenID: screen.id, height: 280)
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

    private func webPreview(version: DesignVersion, web: WebDesignVersionMetadata) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let snapshotPath = web.snapshotPath, let image = NSImage(contentsOfFile: snapshotPath) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 460, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                    )
                    .accessibilityIdentifier("design-studio-web-snapshot")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Label(web.title, systemImage: "globe")
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        ForEach(web.routes) { route in
                            Text("\(route.name) (\(route.path))")
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.quaternary.opacity(0.7), in: Capsule())
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityIdentifier("design-studio-web-fallback")
            }
            Text(web.routes.map(\.name).joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(.rect)
        .onTapGesture(perform: open)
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
            Text("Choose a platform to draft this design once the debate finishes.").foregroundStyle(.secondary)
        } else if room.awaitingDesignPlatform || needsPlatformChoice {
            Text("Choose a platform (iOS, macOS, or Web) to draft this design, or open the studio to start from scratch.").foregroundStyle(.secondary)
        } else {
            Text("There is no design yet. Ask the agent for a draft, or open the studio and start from scratch.").foregroundStyle(.secondary)
        }
    }
}
