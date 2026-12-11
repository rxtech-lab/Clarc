import RxCodeChatKit
import RxCodeCore
import RxCodeDesignKit
import SwiftUI

struct DesignStudioRoot: View {
    let app: AppState
    let planID: UUID
    @State private var chatBridge = ChatBridge()

    var body: some View {
        if !app.isInitialized { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        else if let room = app.codingPlanRoom(for: planID.uuidString) {
            DesignStudioView(room: room).environment(app).environment(chatBridge)
        } else {
            ContentUnavailableView("Planning thread unavailable", systemImage: "doc.questionmark")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct CommentTarget: Equatable {
    let versionID: UUID
    let nodeID: String
    let source: DesignComment.Source
}

struct DesignStudioView: View {
    @Environment(AppState.self) var app
    let room: CodingPlanRoom
    @State private var simulatorMode = false
    @SceneStorage("design-quick-device") private var device: DesignDevice = .iPhone
    @SceneStorage("design-simulator-device") private var rememberedSimulator = ""
    @State private var simulator = StudioSimulator()
    @State var webPreview = WebDesignPreviewController()
    @State private var reconnect = 0
    @State private var expandedRoot = true
    @State private var rotated = false
    @State private var dark = false
    @State private var interaction = DesignInteraction.select
    @State private var webInteraction = DesignInteraction.interact
    @State var versionID: UUID?
    @State private var runtime: DesignRuntime?
    @State var selectedNodeID: String?
    @State var comment: CommentTarget?
    @State private var pickingVersion: DesignVersion?
    @State private var pendingPlatformMode: DesignCreationMode?
    @State private var showingIssues = false
    @State private var approvalWarning: String?
    @State var panel = Panel.chat
    @State private var confirmingReset = false
    @State var error: String?

    enum Panel { case chat, element }

    var cwd: String {
        guard let row = app.threadStore.fetch(id: room.plan.id.uuidString) else { return "" }
        return row.worktreePath ?? (app.projects + [app.globalChatProject]).first { $0.id == row.projectId }?.path ?? ""
    }

    var requestedVersion: DesignVersion? {
        room.designVersions.first { $0.id == versionID } ?? room.designVersions.last
    }

    private var resolvedPlatform: DesignPlatform? {
        room.plan.designPlatform ?? requestedVersion?.platform ?? room.designVersions.last?.platform
    }

    var isWebDesign: Bool {
        resolvedPlatform == .web || requestedVersion?.isWeb == true
    }

    private var isMacOSDesign: Bool {
        resolvedPlatform == .macOS
    }

    private var supportsSimulator: Bool {
        !isWebDesign && !isMacOSDesign
    }

    /// For Web designs, version label and approval target stay bound to the verified, currently displayed Web version.
    var displayedVersion: DesignVersion? {
        if isWebDesign {
            return webPreview.displayedVersion
        }
        return requestedVersion
    }

    var inspected: DesignVersion? {
        if isWebDesign { return webPreview.displayedVersion }
        return (supportsSimulator && simulatorMode) ? simulator.confirmed ?? requestedVersion : requestedVersion
    }

    private var screen: DesignMock.Screen? {
        guard let mock = inspected?.mock else { return nil }
        let useSim = supportsSimulator && simulatorMode
        return mock.screen((useSim ? simulator.screenID : nil) ?? runtime?.visibleScreenID ?? mock.startScreenID)
    }

    func notes(for version: DesignVersion) -> [DesignComment] {
        let origins = Set(room.designVersions.filter { $0.number <= version.number }.map(\.id))
        let scoped = room.designComments.filter { origins.contains($0.versionID) }
        if let web = version.web {
            return WebDesignVersionMetadata.carryForward(comments: scoped, to: web)
        }
        if let mock = version.mock {
            return DesignMock.carryForward(comments: scoped, to: mock)
        }
        return scoped
    }

    private var issueComments: [DesignComment] {
        displayedVersion.map { notes(for: $0).filter { $0.status == .open || $0.status == .orphaned } } ?? []
    }

    private var issues: [DesignIssue] {
        displayedVersion?.mock?.validate() ?? []
    }

    private var issueCount: Int { issueComments.count + issues.count }

    var activeSimulatorMode: Bool { supportsSimulator && simulatorMode }

    private var watchKey: String {
        guard activeSimulatorMode else { return "disabled" }
        return [String(simulatorMode), simulator.deviceID ?? "", String(simulator.device?.booted == true), requestedVersion?.id.uuidString ?? "", String(reconnect)].joined(separator: "/")
    }

    private var webLoadKey: String {
        guard isWebDesign, let target = requestedVersion else { return "none" }
        return target.id.uuidString
    }

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 155, idealWidth: 210, maxWidth: 300)
            centerPane.frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
            sidePanel.frame(minWidth: 250, idealWidth: 310, maxWidth: 440)
        }
        .frame(minWidth: 860, minHeight: 460)
        .navigationTitle("Design Studio")
        .toolbar { studioToolbar }
        .onAppear {
            app.loadDesigns(room)
            WebDesignPreparedRegistry.shared.registerOpenStudio(planID: room.plan.id)
        }
        .onChange(of: room.designVersions.last?.id) { _, id in
            if let id { versionID = id }
        }
        .onChange(of: screen?.id) { expandedRoot = true }
        .onChange(of: requestedVersion?.id, initial: true) {
            if let mock = requestedVersion?.mock {
                runtime = DesignRuntime(mock)
            } else {
                runtime = nil
            }
            selectedNodeID = nil
            comment = nil
        }
        .task(id: webLoadKey) {
            guard isWebDesign, let target = requestedVersion, target.isWeb else { return }
            webPreview.show(version: target, storageBaseURL: app.threadStore.storageRootURL)
        }
        .task(id: activeSimulatorMode) {
            guard supportsSimulator else { return }
            if simulatorMode {
                if !rememberedSimulator.isEmpty { simulator.deviceID = rememberedSimulator }
                await simulator.list()
            } else { simulator.stop(room: room) }
        }
        .task(id: watchKey) {
            guard activeSimulatorMode else { return }
            if let id = simulator.deviceID { rememberedSimulator = id }
            await simulator.watch(requestedVersion, room: room)
        }
        .onDisappear {
            if supportsSimulator { simulator.stop(room: room) }
            webPreview.shutdown()
            WebDesignPreparedRegistry.shared.unregisterOpenStudio(planID: room.plan.id)
        }
        .sheet(item: $pickingVersion) { picked in
            DesignElementPicker(version: picked) { screen, node in
                pickingVersion = nil
                if inspected?.id == picked.id { selectScreen(screen.id) }
                select(node.id, in: picked, source: .simulator)
            }
        }
        .sheet(item: $pendingPlatformMode) { mode in
            DesignPlatformPickerSheet(mode: mode) { platform in
                do {
                    _ = try app.confirmDesignPlatform(platform, mode: mode, room: room, cwd: cwd)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
        .alert(Text(approvalWarning ?? ""), isPresented: Binding(get: { approvalWarning != nil }, set: { if !$0 { approvalWarning = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Approve") { approve() }
        }
        .confirmationDialog(
            isWebDesign ? "Start this Web design from scratch?" : "Start this mock UI from scratch?",
            isPresented: $confirmingReset
        ) {
            Button("Start from Scratch") { startFromScratch() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(isWebDesign
                 ? "This publishes a fresh Web starter as the next version, clears the refinement chat and removes any approval. Earlier versions stay in the version menu."
                 : "This publishes a blank screen as the next version, clears the refinement chat and removes any approval. Earlier versions stay in the version menu.")
        }
        .planningError($error)
    }

    @ViewBuilder private var centerPane: some View {
        if isWebDesign {
            Group {
                if room.designVersions.isEmpty {
                    emptyStudioView
                } else {
                    WebDesignBrowserPane(
                        controller: webPreview,
                        interaction: webInteraction,
                        notesForElement: { picked in
                            guard let current = webPreview.displayedVersion else { return [] }
                            return notes(for: current).filter { $0.nodeID == picked.elementID }
                        },
                        onAddComment: { picked, text in
                            guard let current = webPreview.displayedVersion else { return }
                            try app.addDesignComment(
                                DesignComment(
                                    planID: room.plan.id,
                                    versionID: current.id,
                                    screenID: picked.pagePath,
                                    nodeID: picked.elementID,
                                    nodeLabel: picked.elementLabel,
                                    text: picked.selectedText.map { "“\($0)”\n\n" + text } ?? text,
                                    source: .web,
                                    originVersionNumber: current.number,
                                    originPagePath: picked.pagePath,
                                    originPageName: picked.pageName
                                ),
                                room: room
                            )
                            panel = .chat
                        }
                    )
                }
            }
            .overlay(alignment: .top) { canvasStatus }
            .background(.background.secondary)
        } else {
            nativeCanvas
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !room.designVersions.isEmpty { nativeCanvasBar }
                }
                .overlay(alignment: .top) { canvasStatus }
                .background(.background.secondary)
        }
    }

    @ViewBuilder private var canvasStatus: some View {
        if let progress = room.designProgress {
            PlanStudioProgress(label: progress) { app.stopDesign(room) }
        } else if isWebDesign, let status = webPreview.loadingStatus, webPreview.activeWebView != nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(status).font(.callout)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            .padding()
        } else if let problem = room.designError {
            HStack(spacing: 10) {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
                    .lineLimit(4)
                if room.plan.designPlatform != nil || !room.designVersions.isEmpty {
                    Button("Retry") { app.retryDesign(room: room, cwd: cwd) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!room.canRunDesign)
                        .accessibilityIdentifier("design-retry")
                }
                Button("Dismiss") { room.designError = nil }
                    .controlSize(.small)
            }
            .padding(10)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            .padding()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("design-error-banner")
        } else if isWebDesign, let previewProblem = webPreview.previewError {
            HStack(spacing: 10) {
                Label(previewProblem, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
                    .lineLimit(4)
                if let failedID = webPreview.failedVersionID,
                   let failedVersion = room.designVersions.first(where: { $0.id == failedID }) {
                    Button("Retry") {
                        webPreview.show(version: failedVersion, storageBaseURL: app.threadStore.storageRootURL)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("design-web-retry")
                }
                Button("Dismiss") { webPreview.previewError = nil }
                    .controlSize(.small)
            }
            .padding(10)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            .padding()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("design-web-error-banner")
        } else if isWebDesign, let message = webPreview.pageNavigationMessage {
            HStack(spacing: 10) {
                Label(message, systemImage: "info.circle")
                Button("Dismiss") { webPreview.pageNavigationMessage = nil }
                    .controlSize(.small)
            }
            .padding(10)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            .padding()
        }
    }

    @ToolbarContentBuilder private var studioToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { versionMenu }
        ToolbarItem(placement: .principal) {
            if isWebDesign {
                Picker("Browser interaction", selection: $webInteraction) {
                    Text("Interact").tag(DesignInteraction.interact)
                    Text("Comment").tag(DesignInteraction.select)
                }
                .pickerStyle(.segmented).fixedSize()
                .help("Interact with the website, or click elements to comment on them")
                .accessibilityIdentifier("design-interaction")
            } else {
                Picker("Canvas interaction", selection: $interaction) {
                    Text("Select").tag(DesignInteraction.select)
                    Text("Interact").tag(DesignInteraction.interact)
                }
                .pickerStyle(.segmented).fixedSize()
                .help("Select elements to comment on them, or interact with the mock UI")
                .accessibilityIdentifier("design-interaction")
            }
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
                    app.reworkDesign(
                        room: room,
                        baseVersionID: displayedVersion?.id ?? requestedVersion?.id,
                        commentIDs: comments,
                        issues: problems,
                        cwd: cwd
                    )
                }
            }
        }
        if let approveTarget = displayedVersion {
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { approveButton(approveTarget) }
        }
    }

    private var versionMenu: some View {
        Menu {
            ForEach(room.designVersions.reversed()) { v in
                Button("v\(v.number) · \(v.title)") {
                    versionID = v.id
                    if v.isWeb {
                        webPreview.show(version: v, storageBaseURL: app.threadStore.storageRootURL)
                    }
                }
            }
            if !room.designVersions.isEmpty {
                Divider()
                Button("Start from Scratch…", systemImage: "eraser") { confirmingReset = true }
                    .disabled(!room.canRunDesign)
            }
        } label: {
            Label("v\(displayedVersion?.number ?? 0)", systemImage: "square.stack.3d.up").labelStyle(.titleAndIcon)
        }
        .help("Switch between design versions")
        .accessibilityIdentifier("design-versions")
    }

    private func approveButton(_ version: DesignVersion) -> some View {
        let approved = room.plan.approvedDesignVersionID == version.id
        return Button {
            if activeSimulatorMode, simulator.confirmed?.id != version.id {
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

    /// Preview controls float over the native canvas. Hidden for Web designs; simplified for macOS designs.
    private var nativeCanvasBar: some View {
        HStack(spacing: 10) {
            if supportsSimulator {
                Picker("Preview mode", selection: $simulatorMode) { Text("Quick").tag(false); Text("Simulator").tag(true) }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .accessibilityIdentifier("design-mode")
                Divider().frame(height: 16)
            }
            if activeSimulatorMode {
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
                if !isMacOSDesign {
                    Picker("Device", selection: $device) { ForEach(DesignDevice.allCases) { Text($0.name).tag($0) } }
                        .labelsHidden().fixedSize()
                        .accessibilityIdentifier("design-device")
                    Button("Rotate", systemImage: "rotate.right") { rotated.toggle() }
                        .help("Rotate the device")
                }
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
        guard let version = displayedVersion else { return }
        do { try app.approveDesign(version.id, room: room) } catch { self.error = error.localizedDescription }
    }

    private func handleFirstTimeCreation(_ mode: DesignCreationMode) {
        if room.designVersions.isEmpty, room.plan.designPlatform == nil {
            pendingPlatformMode = mode
            return
        }
        switch mode {
        case .draftWithAgent:
            app.generateDesign(room: room, cwd: cwd)
        case .startFromScratch:
            startFromScratch()
        }
    }

    private func startFromScratch() {
        do {
            try app.startDesignFromScratch(room: room, cwd: cwd)
            panel = .chat
        } catch { self.error = error.localizedDescription }
    }

    @ViewBuilder private var sidebar: some View {
        if isWebDesign {
            WebDesignPagesSidebar(
                version: displayedVersion,
                currentPath: webPreview.currentPath,
                comments: displayedVersion.map { notes(for: $0) } ?? [],
                onSelectPage: webPreview.navigate(to:),
                onCommentPage: { route in
                    guard let current = displayedVersion else { return }
                    webPreview.pickedElement = WebPickedElement(
                        versionID: current.id,
                        pagePath: route.path,
                        pageName: route.name,
                        elementID: "page:\(route.path)",
                        elementLabel: route.name
                    )
                }
            )
        } else {
            VSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Screens").font(.headline).padding(12)
                    List(inspected?.mock?.screens ?? []) { s in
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
    }

    func selectScreen(_ id: String) {
        selectedNodeID = nil
        comment = nil
        if activeSimulatorMode { Task { await simulator.show(id) } } else { runtime?.show(id) }
    }

    private func refine(_ screen: DesignMock.Screen) {
        guard let inspected else { return }
        selectScreen(screen.id)
        select(screen.root.id, in: inspected, source: activeSimulatorMode ? .simulator : .canvas)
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

    @ViewBuilder private var nativeCanvas: some View {
        if activeSimulatorMode {
            VStack(spacing: 8) {
                DesignSimulatorPane(simulator: simulator, room: room, interaction: interaction, retry: {
                    Task { await simulator.list(); reconnect += 1 }
                }) { version, id in
                    if let id, version.mock?.screen(containing: id) != nil { select(id, in: version, source: .simulator) }
                    else { pickingVersion = version }
                }
                .popover(isPresented: Binding(get: { comment?.source == .simulator }, set: { if !$0 { comment = nil } })) { commentEditor }
            }.padding(.vertical, 8)
        } else if let runtime, let version = requestedVersion {
            DesignQuickCanvas(
                runtime: runtime,
                device: isMacOSDesign ? .mac : device,
                rotated: isMacOSDesign ? false : rotated,
                appearance: dark ? .dark : .light,
                interaction: interaction,
                selectedID: selectedNodeID,
                commenting: Binding(
                    get: { comment?.source == .canvas ? comment?.nodeID : nil },
                    set: { if $0 == nil, comment?.source == .canvas { comment = nil } }
                ),
                select: { select($0, in: version, source: .canvas) }
            ) { _ in commentEditor }
        } else {
            emptyStudioView
        }
    }

    private var emptyStudioView: some View {
        ContentUnavailableView {
            Label("No design yet", systemImage: isWebDesign ? "globe" : "rectangle.3.group")
        } description: {
            Text(room.plan.designPlatform == nil
                 ? "Choose iOS, macOS, or Web to draft from the plan with the agent or open a blank starter."
                 : "Let the agent draft the design from the plan, or start with a blank starter and describe what you want.")
        } actions: {
            Button("Draft with Agent") { handleFirstTimeCreation(.draftWithAgent) }
                .buttonStyle(.borderedProminent)
                .disabled(!room.canRunDesign)
                .accessibilityIdentifier("design-draft-with-agent")
            Button("Start from Scratch") { handleFirstTimeCreation(.startFromScratch) }
                .disabled(!room.canRunDesign)
                .accessibilityIdentifier("design-start-from-scratch")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func select(_ id: String, in version: DesignVersion, source: DesignComment.Source) {
        selectedNodeID = id
        comment = .init(versionID: version.id, nodeID: id, source: source)
    }

    private func anchored(_ id: String, source: DesignComment.Source) -> Binding<Bool> {
        Binding(get: { comment?.nodeID == id && comment?.source == source }, set: { value in
            if !value, comment?.nodeID == id, comment?.source == source { comment = nil }
        })
    }


}

extension DesignMock.Node {
    var outlineChildren: [Self]? { children.isEmpty ? nil : children }
}
