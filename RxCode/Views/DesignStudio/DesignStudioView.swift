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
    @State private var panel = Panel.chat
    @State private var confirmingReset = false
    @State private var error: String?

    private enum Panel { case chat, element }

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
                .safeAreaInset(edge: .bottom, spacing: 0) { canvasBar }
                .overlay(alignment: .top) { canvasStatus }
                .background(.background.secondary)
            sidePanel.frame(minWidth: 250, idealWidth: 310, maxWidth: 440)
        }
        .frame(minWidth: 860, minHeight: 460)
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
        .confirmationDialog("Start this mock UI from scratch?", isPresented: $confirmingReset) {
            Button("Start from Scratch") { startFromScratch() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This publishes a blank screen as the next version, clears the refinement chat and removes any approval. Earlier versions stay in the version menu.")
        }
        .planningError($error)
    }

    @ViewBuilder private var canvasStatus: some View {
        if let progress = room.designProgress {
            PlanStudioProgress(label: progress) { app.stopDesign(room) }
        } else if let problem = room.designError {
            HStack {
                Label(problem, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                Button("Dismiss") { room.designError = nil }
            }
            .padding(10).glassEffect(.regular, in: .rect(cornerRadius: 12)).padding()
        }
    }

    @ToolbarContentBuilder private var studioToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { versionMenu }
        ToolbarItem(placement: .principal) {
            Picker("Canvas interaction", selection: $interaction) {
                Text("Select").tag(DesignInteraction.select)
                Text("Interact").tag(DesignInteraction.interact)
            }
            .pickerStyle(.segmented).fixedSize()
            .help("Select elements to comment on them, or interact with the mock UI")
            .accessibilityIdentifier("design-interaction")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { showingIssues.toggle() } label: {
                Label("Issues (\(issueCount))", systemImage: issueCount > 0 ? "exclamationmark.bubble" : "text.bubble")
            }
            .labelStyle(.titleAndIcon)
            .help("Review open comments and layout problems")
            .accessibilityIdentifier("design-issues")
            .popover(isPresented: $showingIssues) {
                DesignIssuesPopover(comments: issueComments, issues: issues, canSend: room.canRunDesign) { comments, problems in
                    showingIssues = false
                    app.reworkDesign(room: room, commentIDs: comments, issues: problems, cwd: cwd)
                }
            }
        }
        if let version {
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { approveButton(version) }
        }
    }

    private var versionMenu: some View {
        Menu {
            ForEach(room.designVersions.reversed()) { v in
                Button("v\(v.number) · \(v.mock.title)") { versionID = v.id }
            }
            if !room.designVersions.isEmpty {
                Divider()
                Button("Start from Scratch…", systemImage: "eraser") { confirmingReset = true }
                    .disabled(!room.canRunDesign)
            }
        } label: {
            Label("v\(version?.number ?? 0)", systemImage: "square.stack.3d.up").labelStyle(.titleAndIcon)
        }
        .help("Switch between design versions")
        .accessibilityIdentifier("design-versions")
    }

    private func approveButton(_ version: DesignVersion) -> some View {
        let approved = room.plan.approvedDesignVersionID == version.id
        return Button {
            if simulatorMode, simulator.confirmed?.id != version.id {
                if let seen = simulator.confirmed ?? simulator.lastConfirmed {
                    approvalWarning = String(localized: "Simulator is showing v\(seen.number). Approve v\(version.number) anyway?")
                } else {
                    approvalWarning = String(localized: "Simulator has not confirmed a version. Approve v\(version.number) anyway?")
                }
            } else { approve() }
        } label: {
            Label(approved ? String(localized: "Approved") : String(localized: "Approve v\(version.number)"),
                  systemImage: approved ? "checkmark.seal.fill" : "checkmark.seal")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!room.canRunDesign || approved)
        .help(room.canRunDesign ? "Approve the selected design" : "Wait for the current turn to finish")
        .accessibilityIdentifier("design-approve")
    }

    /// Preview controls float over the canvas, the way Xcode previews do, so the window toolbar
    /// only holds document actions.
    private var canvasBar: some View {
        HStack(spacing: 10) {
            Picker("Preview mode", selection: $simulatorMode) { Text("Quick").tag(false); Text("Simulator").tag(true) }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("design-mode")
            Divider().frame(height: 16)
            if simulatorMode {
                Picker("Simulator device", selection: $simulator.deviceID) {
                    if simulator.devices.isEmpty { Text("No devices").tag(String?.none) }
                    ForEach(simulator.devices) { d in
                        Text("\(d.name) · iOS \(d.runtime)").tag(Optional(d.id)).disabled(!d.supported)
                    }
                }
                .labelsHidden().fixedSize()
                .accessibilityIdentifier("design-simulator-device")
                if let label = room.designSimulatorStatus.label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label)
                        if case .failed = room.designSimulatorStatus, let prior = simulator.lastConfirmed {
                            Text("Last confirmed v\(prior.number)").foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption).lineLimit(1)
                }
            } else {
                Picker("Device", selection: $device) { ForEach(DesignDevice.allCases) { Text($0.name).tag($0) } }
                    .labelsHidden().fixedSize()
                    .accessibilityIdentifier("design-device")
                Button("Rotate", systemImage: "rotate.right") { rotated.toggle() }
                    .help("Rotate the device")
                Toggle("Dark appearance", systemImage: dark ? "moon.fill" : "sun.max", isOn: $dark)
                    .toggleStyle(.button)
                    .help(dark ? "Use light appearance" : "Use dark appearance")
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, 12).padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("design-canvas-bar")
    }

    private func approve() {
        guard let version else { return }
        do { try app.approveDesign(version.id, room: room) } catch { self.error = error.localizedDescription }
    }

    private func startFromScratch() {
        do {
            try app.startDesignFromScratch(room: room)
            panel = .chat
        } catch { self.error = error.localizedDescription }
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
                        .contextMenu { Button("Refine…", systemImage: "pencil") { refine(s) } }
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

    private func refine(_ screen: DesignMock.Screen) {
        guard let inspected else { return }
        selectScreen(screen.id)
        select(screen.root.id, in: inspected, source: simulatorMode ? .simulator : .canvas)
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
            .contextMenu {
                Button("Refine…", systemImage: "pencil") { if let inspected { select(node.id, in: inspected, source: .tree) } }
            }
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
            } description: {
                Text("Let the agent draft the screens from the plan, or start with a blank screen and describe what you want.")
            } actions: {
                Button("Draft with Agent") { app.generateDesign(room: room, cwd: cwd) }
                    .buttonStyle(.borderedProminent).disabled(!room.canRunDesign)
                Button("Start from Scratch") { startFromScratch() }.disabled(!room.canRunDesign)
                    .accessibilityIdentifier("design-start-from-scratch")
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
                panel = .chat
            }.id(comment.nodeID)
        }
    }

    private var sidePanel: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $panel) {
                Text("Chat").tag(Panel.chat)
                Text("Element").tag(Panel.element)
            }
            .pickerStyle(.segmented).labelsHidden().padding(10)
            .accessibilityIdentifier("design-panel")
            Divider()
            switch panel {
            case .chat: chat
            case .element: inspector
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// Open comments go with the next message. The latest version is the one the agent reworks.
    private var queuedComments: [DesignComment] {
        room.designVersions.last.map { notes(for: $0).filter { $0.status == .open } } ?? []
    }

    private var chat: some View {
        PlanStudioSidebar(
            messages: room.plan.designChat ?? [],
            queued: queuedComments.map { .init(id: $0.id, title: $0.nodeLabel, note: $0.text) },
            progress: room.designProgress,
            hint: room.designVersions.isEmpty ? "Create the first version, then describe changes here."
                : "Right-click an element or a screen to comment on it, or describe a change here.",
            placeholder: "Ask for a change…", isEnabled: room.canRunDesign && !room.designVersions.isEmpty,
            openItem: { id in
                guard let latest = room.designVersions.last, let note = queuedComments.first(where: { $0.id == id }) else { return }
                if !simulatorMode, version?.id != latest.id { versionID = latest.id }
                selectScreen(note.screenID)
                // Selecting another version resets the canvas first.
                Task { select(note.nodeID, in: latest, source: simulatorMode ? .simulator : .canvas) }
            },
            removeItem: { id in
                do { try app.deleteDesignComment(id, room: room) } catch { self.error = error.localizedDescription }
            },
            stop: { app.stopDesign(room) }
        ) { message in
            app.reworkDesign(room: room, commentIDs: Set(queuedComments.map(\.id)), message: message, cwd: cwd)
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

