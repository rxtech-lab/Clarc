import AgentManagementUI
import RxAgentManagement
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct AgentAvatarStudio: View {
    private enum Target {
        case cloud(CloudAgentContact, CloudAgentClient, () async -> Void)
        case local(AgentProfile, PetLookCreationSession, (PetLook) throws -> Void)
    }

    private let target: Target
    @State private var references: [Data] = []
    @State private var extras: [String] = []
    @State private var cloudPreview = CloudAvatarPreview()
    private var design: AvatarDesign? { local?.design ?? cloudPreview.review }
    private var poses: [String] { AvatarDesign.presets + (isLive2D ? [] : extras) }
    private var running: Bool { local?.isRunning == true || local?.preparingStudio == true || status?.isRunning == true }
    @Environment(\.dismiss) private var dismiss
    @State private var pose = "idle"
    @State private var replay = UUID()
    @State private var playing = true
    @State private var mirrored = false
    @State private var backdrop = "Studio"
    @State private var frame = 0.0
    @State private var prompt = ""
    @State private var localRig: Live2DPreview?
    private var isLive2D: Bool { local?.draft?.live2DFolder != nil || status?.agent.avatarLive2D != nil }
    @State private var status: CloudAvatarStatus?
    @State private var restore: CloudAvatarStatus.Run?
    @State private var publishing: PetLook?
    @State private var action = CloudProfileAction()
    @State private var revision = 0
    @State private var turn: Task<Void, Never>?
    @State private var statusError: String?

    init(cloud: CloudAgentContact, api: CloudAgentClient, onUpdated: @escaping () async -> Void) {
        target = .cloud(cloud, api, onUpdated)
        _prompt = State(initialValue: cloud.avatarPrompt ?? "")
    }

    init(local: AgentProfile, session: PetLookCreationSession, save: @escaping (PetLook) throws -> Void) {
        target = .local(local, session, save)
        _extras = State(initialValue: session.design.flatMap { $0.poses.count > 1 ? Array($0.poses.dropFirst(8)) : nil } ?? session.draft?.customPoses ?? [])
    }

    private var local: PetLookCreationSession? {
        if case .local(_, let session, _) = target { return session }
        return nil
    }

    private var name: String {
        switch target {
        case .cloud(let agent, _, _): agent.name
        case .local(let profile, _, _): profile.displayName
        }
    }

    private var sprites: [String: CloudStickerSprite] {
        status?.studioSprites ?? [:]
    }

    private var frameCount: Int {
        if isLive2D { return 120 }
        if let look = local?.draft { return look.columns * (look.sheetCount ?? 1) }
        return sprites[pose]?.frameCount ?? 1
    }

    private func motion(for pose: String) -> PetMotion {
        switch pose {
        case "thinking": .waiting
        case "wave": .waving
        case "happy": .celebration
        case "surprised": .failure
        default: PetMotion(rawValue: pose) ?? .idle
        }
    }

    var body: some View {
        CloudProfileSheet(title: "Avatar Studio · \(name)", action: action, minWidth: 880, idealWidth: 980) {
            HStack(spacing: 0) {
                stage
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                Form {
                    if let design {
                        if let local, design.format == "live2d" {
                            Section {
                                buildMethod(local)
                                if local.useLocalLive2D, local.error != nil {
                                    PetLookAgentMenu(session: local)
                                    LocalAvatarModels(session: local)
                                }
                                if local.useLocalLive2D, local.savedLive2DLayers > 0 {
                                    Text("\(local.savedLive2DLayers) of 11 layers saved")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                            }.disabled(running)
                        }
                        AvatarDesignReview(design, localBuild: local?.useLocalLive2D == true,
                                           retryBuild: design.format == "live2d" && local?.error != nil,
                                           approve: { approve(design) }, edit: {
                            prompt = design.prompt
                            local?.editDesign()
                            cloudPreview.edit()
                        }).disabled(running || statusError != nil)
                    } else if let run = status?.activeGeneration, status?.isRunning == true {
                        Section("Live Generation") {
                            Text(run.title).font(.headline)
                            if let detail = run.refinement ?? run.prompt { Text(detail) }
                            if run.format != "live2d", let plan = run.designPlan ?? run.poses {
                                Text(plan.map(AvatarDesign.title).joined(separator: ", ")).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        editor.disabled(running)
                    }
                    activity
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .frame(width: 380)
                .background(.background.secondary)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if case .local(let profile, let session, let save) = target, let draft = session.draft,
                   design == nil, !PetController.shared.looks.isBuiltin(draft.id) {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save & Use") {
                            do { try save(draft); session.releaseStudio(for: profile.id); dismiss() }
                            catch { action.error = error.localizedDescription }
                        }
                        .disabled(running)
                    }
                }
            }
            .frame(minHeight: 600, idealHeight: 700, maxHeight: .infinity)
        }
        .sheet(item: $publishing) { look in
            LocalAvatarPublishDestination(look: look)
        }
        .task(id: revision) { await watchStatus() }
        .task(id: (local?.draft?.id ?? "") + pose) {
            localRig = nil
            guard let folder = local?.draft?.live2DFolder else { return }
            let current = pose
            let rig = try? await Task.detached { try PetLookStore.previewModel(at: folder, pose: current) }.value
            if !Task.isCancelled { localRig = rig }
        }
        .onDisappear {
            if case .local(let profile, let session, _) = target, !running, session.design == nil,
               session.draft?.id == profile.petLookId {
                session.releaseStudio(for: profile.id)
            }
        }
        .onChange(of: local?.preview.replay) {
            guard let preview = local?.preview else { return }
            pose = poses.first { motion(for: $0) == preview.motion } ?? "idle"
            playing = preview.isPlaying
            frame = preview.frame
            replay = preview.replay
        }
        .confirmationDialog("Restore this avatar?", isPresented: Binding(
            get: { restore != nil }, set: { if !$0 { restore = nil } }
        ), presenting: restore) { run in
            Button("Restore Avatar") {
                guard case .cloud(let contact, let api, let updated) = target,
                      let key = run.storageKey else { return }
                action.perform("Restoring avatar…") {
                    _ = try await api.restoreAvatar(agentId: contact.id, storageKey: key)
                    revision += 1
                    await updated()
                }
            }
        }
    }

    private var stage: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Picker("Backdrop", selection: $backdrop) {
                    ForEach(["Studio", "Desk", "Midnight"], id: \.self) { Text($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if design == nil, local?.draft != nil || status?.agent.avatarUrl != nil || !sprites.isEmpty {
                    AvatarRefineButton(pose: poseTitle(pose), canRefinePose: !isLive2D && hasAnimation(pose)) {
                        generate(refinement: $0, single: $1)
                    }
                    .disabled(running || statusError != nil)
                }
                if design == nil {
                Toggle("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right", isOn: $mirrored)
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .help("Flip horizontally")
                Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                    playing.toggle()
                }
                .labelStyle(.iconOnly)
                .help(playing ? "Pause animation" : "Play animation")
                }
            }
            .controlSize(.regular)
            canvas
            if design == nil && !playing && frameCount > 1 {
                HStack(spacing: 10) {
                    Image(systemName: "film").foregroundStyle(.secondary)
                    Slider(value: $frame, in: 0...Double(frameCount - 1), step: 1)
                        .accessibilityLabel("Animation frame")
                    Text("\(Int(frame) + 1)/\(frameCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, alignment: .trailing)
                }
            }
            if design == nil {
                if extras.isEmpty { posePicker }
                else { ScrollView { posePicker }.frame(height: 175) }
            }
        }
    }

    private var canvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(LinearGradient(colors: backdropColors, startPoint: .topLeading, endPoint: .bottomTrailing))
            Group {
                if let image = design?.image ?? (status?.activeGeneration?.livePoses?[pose] == nil ? cloudPreview.anchor : nil) {
                    AvatarDesignImage(data: image)
                } else { preview }
            }
                .scaleEffect(x: mirrored && design == nil ? -1 : 1, y: 1)
                .padding(24)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.separator, lineWidth: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) { progress.padding(14) }
        .overlay(alignment: .bottomLeading) {
            Label(design != nil ? "Design Preview" : poseTitle(pose), systemImage: design != nil ? "photo" : poseIcon(pose))
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.thinMaterial, in: .capsule)
                .padding(14)
        }
    }

    private var posePicker: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
            ForEach(poses, id: \.self) { item in
                let selected = pose == item
                Button {
                    frame = 0
                    pose = item
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: poseIcon(item))
                            .font(.system(size: 15, weight: .medium))
                            .frame(height: 18)
                        Text(poseTitle(item))
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .foregroundStyle(selected ? Color.accentColor : hasAnimation(item) ? Color.primary : Color.secondary)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
                    }
                    .overlay(alignment: .topTrailing) {
                        if hasAnimation(item) {
                            Circle().fill(.green).frame(width: 6, height: 6).padding(7)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(.rect(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .help(hasAnimation(item) ? "Preview \(poseTitle(item))" : "\(poseTitle(item)) has not been generated yet")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func hasAnimation(_ item: String) -> Bool {
        if isLive2D { return AvatarDesign.presets.contains(item) }
        if let local { return local.draft != nil && (AvatarDesign.presets.contains(item) || local.draft?.customPoses?.contains(item) == true) }
        if let run = status?.activeGeneration, run.poses?.contains(item) == true { return run.livePoses?[item] != nil }
        return sprites[item] != nil
    }

    private func poseIcon(_ item: String) -> String {
        switch item {
        case "idle": "figure.stand"
        case "working": "hammer"
        case "thinking": local != nil ? "hourglass" : "ellipsis.bubble"
        case "wave": "hand.wave"
        case "happy": "face.smiling"
        case "surprised": local != nil ? "xmark.octagon" : "exclamationmark.bubble"
        case "walking": "figure.walk"
        case "resting": "moon.zzz"
        default: "sparkles"
        }
    }

    private func poseTitle(_ item: String) -> String {
        if local != nil {
            if item == "surprised" { return "Failure" }
            if item == "thinking" { return "Waiting" }
        }
        return AvatarDesign.title(item)
    }

    private var backdropColors: [Color] {
        switch backdrop {
        case "Midnight": [.indigo, .black]
        case "Desk": [.orange.opacity(0.15), .brown.opacity(0.35)]
        default: [.mint.opacity(0.18), .indigo.opacity(0.25)]
        }
    }

    @ViewBuilder private var preview: some View {
        switch target {
        case .local(let profile, let session, _):
            if let localRig {
                Live2DPreviewView(rig: localRig, playing: playing, frame: Int(frame))
            } else if let look = session.draft {
                let state = previewState
                PetSpriteView(character: look.character, state: state, size: 230,
                              isAnimationActive: playing, previewFrameIndex: playing ? nil : Int(frame),
                              previewMouthOpen: session.preview.mouth == .automatic ? nil : session.preview.mouth == .open,
                              previewRow: look.customPoses?.firstIndex(of: pose).map { 8 + $0 })
                    .id("\(look.id)-\(pose)-\(replay)")
            } else {
                AgentAvatarView(agent: profile, size: 170, animated: playing, showsStatus: false)
            }
        case .cloud(let contact, let api, _):
            if let current = status?.agent, current.avatarLive2D != nil {
                AgentManagementUI.AgentAvatarView(avatar: current.avatarSource(api: api, previewPose: pose),
                    size: 290, tint: .clear, animated: playing, previewFrame: playing ? nil : Int(frame))
            } else if let sprite = sprites[pose] {
                CloudStickerView(contact: status?.agent ?? contact, api: api, sprite: sprite, size: 258,
                                 playing: playing, frame: Int(frame)) {
                    DesktopCloudAgentAvatar(contact: status?.agent ?? contact, api: api, size: 150)
                }
            } else {
                VStack(spacing: 14) {
                    DesktopCloudAgentAvatar(contact: status?.agent ?? contact, api: api, size: 140)
                        .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    VStack(spacing: 4) {
                        Text("No \(poseTitle(pose)) animation yet").font(.headline)
                        Text("Describe your character to preview a front view.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: 280)
                }
            }
        }
    }

    private var previewState: PetState {
        var state = PetState()
        state.motion = motion(for: pose)
        state.isWalking = state.motion == .walking
        return state
    }

    @ViewBuilder private var progress: some View {
        if let session = local, session.isRunning || session.preparingStudio {
            HStack {
                ProgressView().controlSize(.small)
                Text(session.status)
                Button("Stop") { turn?.cancel(); session.cancel() }
            }
            .padding(10).background(.regularMaterial, in: .capsule)
        } else if let status, status.isRunning, statusError == nil {

            HStack {
                ProgressView().controlSize(.small)
                Text(status.progressLabel)
            }
            .padding(10).background(.regularMaterial, in: .capsule)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    @ViewBuilder private var editor: some View {
        Live2DStudioGuide(ready: isLive2D, localBuild: local?.useLocalLive2D == true)
        if let model = status?.agent.avatarLive2D, case .cloud(let contact, let api, _) = target {
            Section { Live2DExportButton(model: model, api: api, agentID: contact.id) }
        } else if let draft = local?.draft, let folder = draft.live2DFolder {
            Section {
                Button("Publish to Flowcy…", systemImage: "icloud.and.arrow.up") { publishing = draft }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("avatar-publish-flowcy")
                Button("Show Live2D Model in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("avatar.model3.json")])
                }
            }
        }
        Section {
            TextField("Prompt", text: $prompt,
                      prompt: Text("Describe the character, outfit and style"),
                      axis: .vertical)
                .labelsHidden()
                .lineLimit(4...8)
        } header: {
            Text("Appearance")
        }
        AvatarReferences(images: $references)
        if let session = local {
            Section("Design Models") {
                buildMethod(session)
                PetLookAgentMenu(session: session)
                LocalAvatarModels(session: session)
            }
        }
        Section {
            Button("Preview Front View", systemImage: "sparkles", action: { generate() })
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled((local == nil && (status == nil || statusError != nil))
                    || (local != nil && cloudOptional(prompt) == nil && references.isEmpty))
        }
    }

    private func buildMethod(_ session: PetLookCreationSession) -> some View {
        @Bindable var session = session
        return Picker("Build with", selection: $session.useLocalLive2D) {
            Text("Local agent").tag(true)
            Text("Flowcy Cloud").tag(false)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("avatar-build-method")
    }

    private func generate(refinement: String? = nil, single: Bool = false) {
        let text = refinement ?? cloudOptional(prompt) ?? (references.isEmpty ? nil : "Match the reference images.")
        switch target {
        case .cloud(let agent, let api, _):
            let selected = single ? [pose] : AvatarDesign.presets
            action.perform("Preparing design…") {
                _ = try await api.designAvatar(agentId: agent.id, poses: selected, prompt: refinement == nil ? text : nil,
                    refinement: refinement,
                    transparent: true, references: references, revise: cloudPreview.editingID, live2D: !single)
                status = nil
                revision += 1
            }
        case .local(let profile, let session, _):
            session.retainStudio(for: profile.id)
            turn = Task {
                await session.createDesign(prompt: text ?? "Preserve the current look.", images: references,
                                           extras: single ? extras : [], refine: refinement != nil, single: single ? pose : nil, live2D: !single)
            }
        }
    }

    private func approve(_ design: AvatarDesign) {
        switch target {
        case .cloud(let agent, let api, let updated):
            action.perform(design.format == "live2d" ? "Starting Live2D build…" : "Queuing poses…") {
                _ = try await api.approveAvatar(agentId: agent.id, designID: design.id)
                cloudPreview.edit(revising: false)
                references = []
                pose = design.poses.first ?? "idle"
                frame = 0
                status = nil
                revision += 1
                await updated()
            }
        case .local(_, let session, _):
            turn = Task {
                await session.approveDesign(design.id)
                if session.error == nil && !Task.isCancelled {
                    prompt = ""
                    pose = "idle"
                    frame = 0
                    references = []
                }
            }
        }
    }

    @ViewBuilder private var activity: some View {
        if let session = local {
            if let error = session.error {
                Section { StudioErrorRow(message: error) }
            }
            if !session.messages.isEmpty {
                Section("Activity") {
                    ForEach(session.messages) { message in
                        if !message.content.isEmpty {
                            MarkdownContentView(text: message.content, showsTrailingCursor: message.isStreaming, style: .rxCodeCompact)
                        }
                        ForEach(message.toolCalls) { tool in
                            Label(tool.name, systemImage: tool.result == nil ? "clock" : "wrench.and.screwdriver")
                                .font(.caption)
                        }
                    }
                }
            }
        } else if let statusError {
            Section {
                StudioErrorRow(message: statusError)
                Button("Retry", systemImage: "arrow.clockwise") { revision += 1 }
            }
        } else if let status {
            if let error = status.agent.avatarError {
                Section { StudioErrorRow(message: error) }
            }
            Section("Generation History") {
                if status.history.isEmpty {
                    Text("No generations yet.").foregroundStyle(.secondary)
                }
                ForEach(status.history) { run in
                    historyRow(run, isBusy: status.isRunning)
                }
            }
        } else {
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading avatar status…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func historyRow(_ run: CloudAvatarStatus.Run, isBusy: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                switch run.status {
                case "succeeded": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case "failed": Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                case "pending": ProgressView().controlSize(.mini)
                default: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(run.title).font(.callout.weight(.semibold)).lineLimit(2)
                    Spacer(minLength: 6)
                    if run.isCurrent {
                        Text("Current")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.18), in: .capsule)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                if let error = run.error {
                    Text(StudioErrorRow.friendly(error)).font(.caption).foregroundStyle(.red).lineLimit(3)
                } else if let detail = run.refinement ?? run.prompt, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                HStack {
                    Text(run.stage.replacingOccurrences(of: "_", with: " ").capitalized)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if run.designPlan == nil, !run.isCurrent, run.storageKey != nil, run.status == "succeeded" {
                        Button("Restore…") { restore = run }
                            .controlSize(.small)
                            .disabled(isBusy)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func watchStatus() async {
        guard case .cloud(let contact, let api, let updated) = target else { return }
        statusError = nil
        do {
            while !Task.isCancelled {
                let snapshot = try await api.avatarStatus(agentId: contact.id)
                try Task.checkCancellation()
                let wasRunning = status?.isRunning == true || status?.agent.avatarUpdatedAt != snapshot.agent.avatarUpdatedAt
                let live = snapshot.activeGeneration?.livePoses ?? [:]
                if !live.isEmpty, live[pose] == nil, let ready = live.keys.sorted().first {
                    pose = ready
                    frame = 0
                }
                for key in (Array(snapshot.studioSprites.keys) + (snapshot.review?.designPlan ?? snapshot.activeGeneration?.poses ?? [])).sorted()
                    where key.hasPrefix("custom-") && !extras.contains(key) { extras.append(key) }
                try await cloudPreview.update(snapshot, api: api)
                status = snapshot
                if !snapshot.isRunning {
                    if wasRunning { await updated() }
                }
                try await Task.sleep(for: .seconds(snapshot.isRunning ? 2 : 8))
            }
        } catch {
            if !Task.isCancelled { statusError = error.localizedDescription }
        }
    }
}

#if DEBUG
#Preview("Cloud Avatar Studio") {
    let json = #"{"id":"preview","name":"Zoey","slug":"zoey","instructions":"","status":"active","tag":"cloud","initials":"ZO","avatarStatus":"none","bio":"Zoey is a cute agent"}"#
    let contact = try! JSONDecoder().decode(CloudAgentContact.self, from: Data(json.utf8))
    let api = CloudAgentClient(baseURL: URL(string: "https://preview.invalid")!) { _ in nil }
    return AgentAvatarStudio(cloud: contact, api: api, onUpdated: {})
        .frame(width: 980, height: 700)
        .preferredColorScheme(.dark)
}
#endif
