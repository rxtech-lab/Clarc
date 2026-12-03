import RxCodeCore
import RxCodeDesignKit
import SwiftUI

struct DesignStudioRoot: View {
    let app: AppState
    let planID: UUID

    var body: some View {
        if !app.isInitialized { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        else if let room = app.codingPlanRoom(for: planID.uuidString) {
            DesignStudioView(room: room).environment(app)
        } else {
            ContentUnavailableView("Planning thread unavailable", systemImage: "doc.questionmark")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct CommentTarget: Equatable {
    let versionID: UUID
    let nodeID: String
    let source: DesignComment.Source
}

struct DesignStudioView: View {
    @Environment(AppState.self) private var app
    let room: CodingPlanRoom
    @State private var simulatorMode = false
    @SceneStorage("design-quick-device") private var device: DesignDevice = .iPhone
    @SceneStorage("design-simulator-device") private var rememberedSimulator = ""
    @State private var simulator = StudioSimulator()
    @State private var reconnect = 0
    @State private var expandedRoot = true
    @State private var rotated = false
    @State private var dark = false
    @State private var interaction = DesignInteraction.select
    @State private var versionID: UUID?
    @State private var runtime: DesignRuntime?
    @State private var selectedNodeID: String?
    @State private var comment: CommentTarget?
    @State private var pickingVersion: DesignVersion?
    @State private var showingIssues = false
    @State private var approvalWarning: String?
    @State private var error: String?

    private var cwd: String {
        guard let row = app.threadStore.fetch(id: room.plan.id.uuidString) else { return "" }
        return row.worktreePath ?? (app.projects + [app.globalChatProject]).first { $0.id == row.projectId }?.path ?? ""
    }
    private var version: DesignVersion? { room.designVersions.first { $0.id == versionID } ?? room.designVersions.last }
    private var inspected: DesignVersion? { simulatorMode ? simulator.confirmed ?? version : version }
    private var screen: DesignMock.Screen? {
        guard let mock = inspected?.mock else { return nil }
        return mock.screen((simulatorMode ? simulator.screenID : nil) ?? runtime?.visibleScreenID ?? mock.startScreenID)
    }
    private func notes(for version: DesignVersion) -> [DesignComment] {
        let origins = Set(room.designVersions.filter { $0.number <= version.number }.map(\.id))
        return DesignMock.carryForward(comments: room.designComments.filter { origins.contains($0.versionID) }, to: version.mock)
    }
    private var issueComments: [DesignComment] {
        version.map { notes(for: $0).filter { $0.status == .open || $0.status == .orphaned } } ?? []
    }
    private var issues: [DesignIssue] { version?.mock.validate() ?? [] }
    private var issueCount: Int { issueComments.count + issues.count }
    private var watchKey: String {
        [String(simulatorMode), simulator.deviceID ?? "", String(simulator.device?.booted == true), version?.id.uuidString ?? "", String(reconnect)].joined(separator: "/")
    }

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 155, idealWidth: 210, maxWidth: 300)
            canvas.frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                .background(.background.secondary)
            inspector.frame(minWidth: 150, idealWidth: 204, maxWidth: 270)
        }
        .frame(minWidth: 760, minHeight: 460)
        .navigationTitle("Design Studio")
        .toolbar { studioToolbar }
        .onAppear { app.loadDesigns(room) }
        .onChange(of: room.designVersions.last?.id) { _, id in versionID = id }
        .onChange(of: screen?.id) { expandedRoot = true }
        .onChange(of: version?.id, initial: true) {
            runtime = version.map { DesignRuntime($0.mock) }
            selectedNodeID = nil
            comment = nil
        }
        .task(id: simulatorMode) {
            if simulatorMode {
                if !rememberedSimulator.isEmpty { simulator.deviceID = rememberedSimulator }
                await simulator.list()
            } else { simulator.stop(room: room) }
        }
        .task(id: watchKey) {
            guard simulatorMode else { return }
            if let id = simulator.deviceID { rememberedSimulator = id }
            await simulator.watch(version, room: room)
        }
        .onDisappear { simulator.stop(room: room) }
        .sheet(item: $pickingVersion) { picked in
            DesignElementPicker(version: picked) { screen, node in
                pickingVersion = nil
                if inspected?.id == picked.id { selectScreen(screen.id) }
                select(node.id, in: picked, source: .simulator)
            }
        }
        .alert(Text(approvalWarning ?? ""), isPresented: Binding(get: { approvalWarning != nil }, set: { if !$0 { approvalWarning = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Approve") { approve() }
        }
        .planningError($error)
        .overlay(alignment: .bottom) {
            if let progress = room.designProgress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress)
                    Button("Cancel") { room.designTask?.cancel() }
                }.padding(10).background(.regularMaterial, in: .capsule).padding()
            } else if let problem = room.designError {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                    Button("Dismiss") { room.designError = nil }
                }.padding(10).background(.regularMaterial, in: .rect(cornerRadius: 10)).padding()
            }
        }
    }

    @ToolbarContentBuilder private var studioToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Picker("Preview mode", selection: $simulatorMode) { Text("Quick").tag(false); Text("Simulator").tag(true) }
                .pickerStyle(.segmented).fixedSize().accessibilityIdentifier("design-mode")
            if simulatorMode {
                Picker("Simulator device", selection: $simulator.deviceID) {
                    if simulator.devices.isEmpty { Text("No devices").tag(String?.none) }
                    ForEach(simulator.devices) { d in
                        Text("\(d.name) · iOS \(d.runtime)").tag(Optional(d.id)).disabled(!d.supported)
                    }
                }.labelsHidden().accessibilityIdentifier("design-simulator-device")
                if let label = room.designSimulatorStatus.label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label)
                        if case .failed = room.designSimulatorStatus, let prior = simulator.lastConfirmed {
                            Text("Last confirmed v\(prior.number)")
                        }
                    }.font(.caption).padding(.horizontal, 7).padding(.vertical, 4).background(.quaternary, in: .capsule)
                }
            } else {
                Picker("Device", selection: $device) { ForEach(DesignDevice.allCases) { Text($0.name).tag($0) } }
                    .labelsHidden().accessibilityIdentifier("design-device")
                Button("Rotate", systemImage: "rotate.right") { rotated.toggle() }.labelStyle(.iconOnly)
                Toggle("Dark appearance", systemImage: dark ? "moon.fill" : "sun.max", isOn: $dark).labelStyle(.iconOnly)
            }
            Picker("Canvas interaction", selection: $interaction) {
                Text("Select").tag(DesignInteraction.select)
                Text("Interact").tag(DesignInteraction.interact)
            }.pickerStyle(.segmented).fixedSize().accessibilityIdentifier("design-interaction")
        }
        ToolbarItemGroup {
            Menu {
                ForEach(room.designVersions.reversed()) { v in
                    Button("v\(v.number) · \(v.mock.title)") { versionID = v.id }
                }
            } label: { Text("v\(version?.number ?? 0)") }
            .accessibilityIdentifier("design-versions")
            Button { showingIssues.toggle() } label: {
                Label("Issues (\(issueCount))", systemImage: "text.bubble")
            }.labelStyle(.titleAndIcon).accessibilityIdentifier("design-issues")
            .popover(isPresented: $showingIssues) {
                DesignIssuesPopover(comments: issueComments, issues: issues, canSend: room.canRunDesign) { comments, problems in
                    showingIssues = false
                    app.reworkDesign(room: room, commentIDs: comments, issues: problems, cwd: cwd)
                }
            }
            if let version {
                let approved = room.plan.approvedDesignVersionID == version.id
                Button(approved ? String(localized: "Approved") : String(localized: "Approve v\(version.number)")) {
                    if simulatorMode, simulator.confirmed?.id != version.id {
                        if let seen = simulator.confirmed ?? simulator.lastConfirmed {
                            approvalWarning = String(localized: "Simulator is showing v\(seen.number). Approve v\(version.number) anyway?")
                        } else {
                            approvalWarning = String(localized: "Simulator has not confirmed a version. Approve v\(version.number) anyway?")
                        }
                    } else { approve() }
                }.disabled(!room.canRunDesign || approved)
                    .help(room.canRunDesign ? "Approve the selected design" : "Wait for the current turn to finish")
                    .accessibilityIdentifier("design-approve")
            }
        }
    }

    private func approve() {
        guard let version else { return }
        do { try app.approveDesign(version.id, room: room) } catch { self.error = error.localizedDescription }
    }

    private var sidebar: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Screens").font(.headline).padding(12)
                List(inspected?.mock.screens ?? []) { s in
                    Button { selectScreen(s.id) } label: {
                        Label(s.name, systemImage: "rectangle").frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("design-screen-\(s.id)")
                        .accessibilityAddTraits(screen?.id == s.id ? .isSelected : [])
                        .listRowBackground(screen?.id == s.id ? Color.accentColor.opacity(0.16) : Color.clear)
                }.listStyle(.sidebar)
            }.frame(minHeight: 100, idealHeight: 190)
            VStack(alignment: .leading, spacing: 0) {
                Text("Layout tree").font(.headline).padding(12)
                if let screen {
                    List {
                        if screen.root.children.isEmpty { treeRow(screen.root) }
                        else {
                            DisclosureGroup(isExpanded: $expandedRoot) {
                                OutlineGroup(screen.root.children, children: \.outlineChildren) { node in treeRow(node) }
                            } label: { treeRow(screen.root) }
                        }
                    }.listStyle(.sidebar).id(screen.id)
                } else { Spacer() }
            }.frame(minHeight: 160, maxHeight: .infinity)
        }
    }

    private func selectScreen(_ id: String) {
        selectedNodeID = nil
        comment = nil
        if simulatorMode { Task { await simulator.show(id) } } else { runtime?.show(id) }
    }

    private func treeRow(_ node: DesignMock.Node) -> some View {
        let count = inspected.map { notes(for: $0).filter { $0.nodeID == node.id }.count } ?? 0
        return Button {
            if let inspected { select(node.id, in: inspected, source: .tree) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.label).lineLimit(1)
                    if node.label != node.kind.name { Text(node.kind.name).font(.caption2).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if count > 0 { Text(count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.tint) }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("design-tree-\(node.id)")
            .accessibilityAddTraits(node.id == selectedNodeID ? .isSelected : [])
            .popover(isPresented: anchored(node.id, source: .tree)) { commentEditor }
    }

    @ViewBuilder private var canvas: some View {
        if simulatorMode {
            VStack(spacing: 8) {
                DesignSimulatorPane(simulator: simulator, room: room, interaction: interaction, retry: {
                    Task { await simulator.list(); reconnect += 1 }
                }) { version, id in
                    if let id, version.mock.screen(containing: id) != nil { select(id, in: version, source: .simulator) }
                    else { pickingVersion = version }
                }
                .popover(isPresented: Binding(get: { comment?.source == .simulator }, set: { if !$0 { comment = nil } })) { commentEditor }
            }.padding(.vertical, 8)
        } else if let runtime, let version {
            DesignQuickCanvas(runtime: runtime, device: device, rotated: rotated, appearance: dark ? .dark : .light,
                             interaction: interaction, selectedID: selectedNodeID, commenting: Binding(
                                get: { comment?.source == .canvas ? comment?.nodeID : nil },
                                set: { if $0 == nil, comment?.source == .canvas { comment = nil } }
                             ), select: { select($0, in: version, source: .canvas) }) { _ in commentEditor }
        } else {
            ContentUnavailableView {
                Label("No mock UI yet", systemImage: "rectangle.3.group")
            } actions: {
                Button("Create Mock UI") { app.generateDesign(room: room, cwd: cwd) }.disabled(!room.canRunDesign)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func select(_ id: String, in version: DesignVersion, source: DesignComment.Source) {
        selectedNodeID = id
        comment = .init(versionID: version.id, nodeID: id, source: source)
    }

    private func anchored(_ id: String, source: DesignComment.Source) -> Binding<Bool> {
        Binding(get: { comment?.nodeID == id && comment?.source == source }, set: { value in
            if !value, comment?.nodeID == id, comment?.source == source { comment = nil }
        })
    }

    @ViewBuilder private var commentEditor: some View {
        if let comment, let v = room.designVersions.first(where: { $0.id == comment.versionID }),
           let screen = v.mock.screen(containing: comment.nodeID), let node = screen.root.node(id: comment.nodeID) {
            DesignCommentPopover(node: node, notes: notes(for: v).filter { $0.nodeID == node.id }) { text in
                try app.addDesignComment(.init(planID: room.plan.id, versionID: v.id, screenID: screen.id,
                                               nodeID: node.id, nodeLabel: node.label, text: text, source: comment.source), room: room)
                self.comment = nil
            }.id(comment.nodeID)
        }
    }

    @ViewBuilder private var inspector: some View {
        if let selectedNodeID, let mock = inspected?.mock, let s = mock.screen(containing: selectedNodeID), let n = s.root.node(id: selectedNodeID) {
            Form {
                Section("Element") {
                    LabeledContent("Kind", value: n.kind.name)
                    LabeledContent("ID", value: n.id).accessibilityIdentifier("design-selected-node")
                    LabeledContent("Screen", value: s.name)
                }
                if !n.props.isEmpty {
                    Section("Properties") {
                        ForEach(n.props.keys.sorted(), id: \.self) { key in
                            LabeledContent(key, value: n.props[key]?.stringValue ?? n.props[key]?.description ?? "")
                        }
                    }
                }
            }.formStyle(.grouped).textSelection(.enabled)
        } else {
            ContentUnavailableView("Select an element", systemImage: "cursorarrow.click")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension DesignMock.Node {
    var outlineChildren: [Self]? { children.isEmpty ? nil : children }
}

