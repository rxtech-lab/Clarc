import AVKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct PlanStoryboardSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let room: CodingPlanRoom
    let versionID: UUID
    let cwd: String
    let sourcePlan: Bool
    /// The scene to comment on as soon as the studio opens.
    var initialRefinement: UUID?
    @State var selection: UUID?
    @State private var refining: UUID?
    @State private var showingChat = true
    @State private var confirmingReset = false
    @State private var error: String?

    private var version: CodingPlan.Version? { room.plan.versions.first { $0.id == versionID } }
    private var scenes: [PlanStoryboardScene] { version?.storyboard ?? [] }
    private var editable: Bool { sourcePlan && room.plan.approvedVersionID == nil && !room.isHandingOff }
    private var canEdit: Bool { editable && room.storyboardProgress == nil && room.canContinuePlan }

    var body: some View {
        HStack(spacing: 0) {
            NavigationStack {
                board
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("Storyboard")
                    .navigationDestination(item: $selection) { id in
                        if let index = scenes.firstIndex(where: { $0.id == id }) { sceneDetail(scenes[index], index: index) }
                    }
                    .toolbar { toolbar }
            }
            .overlay(alignment: .bottom) {
                if let progress = room.storyboardProgress { PlanStudioProgress(label: progress) }
            }
            if editable, showingChat {
                Divider()
                chat.frame(width: 310)
            }
        }
        .frame(minWidth: 760, idealWidth: 1040, maxWidth: .infinity, minHeight: 480, idealHeight: 660, maxHeight: .infinity)
        .confirmationDialog("Start this storyboard from scratch?", isPresented: $confirmingReset) {
            Button("Start from Scratch", role: .destructive) {
                do { try appState.startStoryboardFromScratch(room: room, versionID: versionID); selection = nil; showingChat = true }
                catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the scenes and the refinement chat from this plan version.")
        }
        .planningError($error)
        .onChange(of: room.storyboardError) { _, problem in if let problem { error = problem } }
        .task {
            guard let initialRefinement else { return }
            // A popover needs its sheet to finish opening first.
            try? await Task.sleep(for: .milliseconds(450))
            refining = initialRefinement
        }
    }

    @ViewBuilder private var board: some View {
        if scenes.isEmpty {
            ContentUnavailableView {
                Label("Empty Storyboard", systemImage: "rectangle.split.2x2")
            } description: {
                if editable { Text("Let the agent draft four scenes from the plan, or describe your own in the chat.") }
            } actions: {
                if editable {
                    Button("Draft with Agent") { appState.draftStoryboard(room: room, versionID: versionID, cwd: cwd) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canEdit)
                        .accessibilityIdentifier("storyboard-draft")
                }
            }
        } else {
            ScrollView {
                PlanStoryboardGrid(scenes: scenes, queued: Set(room.storyboardRefinements.map(\.id)),
                                   refining: $refining, refine: canEdit ? { refining = $0 } : nil) { selection = $0 } editor: { scene, index in
                    refinementEditor(scene, index: index)
                }
                .padding()
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if editable, version?.pendingStoryboardPrompts != nil, !scenes.isEmpty {
            ToolbarItem {
                Button("Render Updated Storyboard") { appState.draftStoryboard(room: room, versionID: versionID, cwd: cwd) }
                    .disabled(!canEdit)
            }
        }
        if editable, !scenes.isEmpty {
            ToolbarItem {
                Button("Start from Scratch…", systemImage: "eraser") { confirmingReset = true }
                    .labelStyle(.titleOnly)
                    .disabled(!canEdit)
                    .accessibilityIdentifier("storyboard-start-over")
            }
        }
        if editable {
            ToolbarItem {
                Button(showingChat ? "Hide Chat" : "Show Chat", systemImage: "sidebar.right") { showingChat.toggle() }
                    .accessibilityIdentifier("storyboard-toggle-chat")
            }
        }
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
    }

    private var chat: some View {
        PlanStudioSidebar(
            messages: room.plan.storyboardChat ?? [], queued: queuedItems, progress: room.storyboardProgress,
            hint: scenes.isEmpty ? "Describe the story you want to tell." : "Right-click a scene to comment on it, or describe a change here.",
            placeholder: scenes.isEmpty ? "Describe the scenes…" : "Ask for a change…",
            isEnabled: canEdit, openItem: { selection = nil; refining = $0 },
            removeItem: { id in room.storyboardRefinements.removeAll { $0.id == id } },
            stop: { room.storyboardTask?.cancel() }
        ) { message in
            appState.refineStoryboard(room: room, versionID: versionID, message: message, cwd: cwd)
            return true
        }
    }

    private var queuedItems: [PlanStudioMessage.Item] {
        room.storyboardRefinements.compactMap { item in
            guard let index = scenes.firstIndex(where: { $0.id == item.id }) else { return nil }
            return .init(id: item.id, title: String(localized: "Scene \(index + 1)"), note: AppState.storyboardNote(item, scene: scenes[index]))
        }
    }

    private func refinementEditor(_ scene: PlanStoryboardScene, index: Int) -> some View {
        let queued = room.storyboardRefinements.first { $0.id == scene.id }
        return StoryboardRefinementPopover(
            title: String(localized: "Scene \(index + 1)"), scene: scene,
            item: queued ?? .init(id: scene.id, medium: scene.medium), isQueued: queued != nil,
            remove: { refining = nil; room.storyboardRefinements.removeAll { $0.id == scene.id } }
        ) { item in
            if let index = room.storyboardRefinements.firstIndex(where: { $0.id == item.id }) { room.storyboardRefinements[index] = item }
            else { room.storyboardRefinements.append(item) }
            refining = nil
            showingChat = true
        }
    }

    private func sceneDetail(_ scene: PlanStoryboardScene, index: Int) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if scene.medium == .video, let url = scene.video {
                    StoryboardClip(url: url).aspectRatio(16 / 9, contentMode: .fit)
                } else {
                    StoryboardStill(url: scene.image)
                }
                MarkdownContentView(text: scene.prompt)
                if editable {
                    Picker("Scene medium", selection: Binding(get: { scene.medium }, set: { medium in
                        guard var scenes = version?.storyboard,
                              let offset = scenes.firstIndex(where: { $0.id == scene.id }) else { return }
                        scenes[offset].medium = medium
                        do { try appState.saveStoryboard(scenes, versionID: versionID, room: room) }
                        catch { self.error = error.localizedDescription }
                    })) {
                        Text("Image").tag(PlanStoryboardScene.Medium.image)
                        Text("Video").tag(PlanStoryboardScene.Medium.video)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!canEdit)
                    Button(scene.selectedFile == nil ? "Generate Video" : "Regenerate \(scene.medium == .image ? "Image" : "Video")") {
                        appState.runStoryboard(room) {
                            try await appState.regenerateStoryboardScene(scene, room: room, versionID: versionID)
                        }
                    }
                    .disabled(!canEdit)
                }
            }
            .padding()
        }
        .navigationTitle("Scene \(index + 1)")
    }
}

private struct StoryboardRefinementPopover: View {
    let title: String
    let scene: PlanStoryboardScene
    @State var item: StoryboardRefinement
    let isQueued: Bool
    let remove: () -> Void
    let save: (StoryboardRefinement) -> Void
    @FocusState private var focused: Bool

    private var canSave: Bool { !item.note.isEmpty || item.medium != scene.medium }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Picker("Scene medium", selection: $item.medium) {
                Text("Image").tag(PlanStoryboardScene.Medium.image)
                Text("Video").tag(PlanStoryboardScene.Medium.video)
            }
            .pickerStyle(.segmented).labelsHidden()
            TextField("What should change in this scene?", text: $item.note, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(submit)
                .accessibilityIdentifier("storyboard-comment-text")
            HStack {
                if isQueued { Button("Remove", role: .destructive, action: remove) }
                Spacer()
                Button(isQueued ? "Save" : "Add to Chat", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                    .accessibilityIdentifier("storyboard-queue-comment")
            }
        }
        .padding(16)
        .frame(width: 310)
        .onAppear { focused = true }
    }

    private func submit() {
        item.note = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if canSave { save(item) }
    }
}

struct PlanStoryboardGrid<Editor: View>: View {
    let scenes: [PlanStoryboardScene]
    var queued: Set<UUID> = []
    var refining: Binding<UUID?> = .constant(nil)
    var refine: ((UUID) -> Void)?
    let open: (UUID) -> Void
    @ViewBuilder let editor: (PlanStoryboardScene, Int) -> Editor

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 2), spacing: 18) {
            ForEach(Array(scenes.enumerated()), id: \.element.id) { index, scene in
                Button { open(scene.id) } label: {
                    VStack(alignment: .leading) {
                        StoryboardStill(url: scene.image)
                            .overlay {
                                if queued.contains(scene.id) { Rectangle().strokeBorder(ClaudeTheme.accent, lineWidth: 2).allowsHitTesting(false) }
                            }
                        HStack(spacing: 6) {
                            Label("Scene \(index + 1)", systemImage: scene.medium == .video ? "video" : "photo")
                            if queued.contains(scene.id) {
                                Image(systemName: "text.bubble.fill").foregroundStyle(ClaudeTheme.accentText)
                                    .accessibilityLabel("Comment queued")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if let refine { Button("Refine…", systemImage: "pencil") { refine(scene.id) } }
                    Button("Open Scene", systemImage: "arrow.up.left.and.arrow.down.right") { open(scene.id) }
                }
                .popover(isPresented: Binding(get: { refining.wrappedValue == scene.id }, set: { shown in
                    if !shown, refining.wrappedValue == scene.id { refining.wrappedValue = nil }
                })) { editor(scene, index) }
                .accessibilityHint(scene.prompt)
                .accessibilityIdentifier("coding-plan-storyboard-scene-\(scene.id)")
                .accessibilityAction(named: "Refine") { refine?(scene.id) }
            }
        }
    }
}

extension PlanStoryboardGrid where Editor == EmptyView {
    init(scenes: [PlanStoryboardScene], refine: ((UUID) -> Void)?, open: @escaping (UUID) -> Void) {
        self.init(scenes: scenes, refine: refine, open: open) { _, _ in EmptyView() }
    }
}

private struct StoryboardStill: View {
    let url: URL
    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image): image.resizable().scaledToFit()
            case .failure: ContentUnavailableView("Image Unavailable", systemImage: "photo")
            default: ProgressView()
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(16 / 9, contentMode: .fit)
    }
}

private struct StoryboardClip: View {
    let url: URL
    @State private var player = AVPlayer()
    var body: some View {
        VideoPlayer(player: player)
            .task(id: url) { player.replaceCurrentItem(with: AVPlayerItem(url: url)) }
            .onDisappear { player.pause() }
    }
}
