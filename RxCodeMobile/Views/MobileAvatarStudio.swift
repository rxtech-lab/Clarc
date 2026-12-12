import AgentManagementUI
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileAvatarDraft {
    let id: String
    let sprite: UIImage
}

enum MobileAvatarTarget {
    case local(AgentProfile, MobileAgentAvatar, (MobileAvatarDraft) -> Void)
    case cloud(CloudAgentContact)

    var contact: CloudAgentContact? {
        if case .cloud(let contact) = self { return contact }
        return nil
    }
}

struct MobileAvatarStudioButton: View {
    let target: MobileAvatarTarget
    @State private var presented = false

    var body: some View {
        Button("Avatar Studio", systemImage: "person.crop.square") {
            MobileHaptics.buttonTap()
            presented = true
        }
        .accessibilityIdentifier("agent-avatar-studio")
        .sheet(isPresented: $presented) { MobileAvatarStudio(target: target) }
    }
}

private struct MobileAvatarStudio: View {
    let target: MobileAvatarTarget
    @EnvironmentObject private var state: MobileAppState
    @Environment(FlowcyAgentState.self) private var cloud
    @Environment(\.dismiss) private var dismiss
    @State private var action = FlowcyCloudAction()
    @State private var pose = StudioPose.idle
    @State private var prompt = ""
    @State private var extras: [String] = []
    @State private var references: [Data] = []
    @State private var cloudPreview = CloudAvatarPreview()
    @State private var localDesign: AvatarDesign?
    private var design: AvatarDesign? { localDesign ?? cloudPreview.review }
    @State private var status: CloudAvatarStatus?
    @State private var statusError: String?
    @State private var refresh = 0
    @State private var restore: CloudAvatarStatus.Run?
    @State private var draft: MobileAvatarDraft?
    @State private var sessionID = UUID()
    @State private var progress: String?
    @State private var turn: Task<Void, Never>?
    @State private var started = false
    @State private var designerKey = ""
    @State private var imageKey = ""
    @State private var imageModels: [String: String] = [:]
    @State private var catalogError: String?
    @State private var catalogRevision = 0
    @State private var loadingCatalog = false
    @FocusState private var writing: Bool

    init(target: MobileAvatarTarget) {
        self.target = target
        _prompt = State(initialValue: target.contact?.avatarPrompt ?? "")
        if case .local(let profile, _, _) = target {
            _sessionID = State(initialValue: profile.id)
        }
    }

    private var contact: CloudAgentContact? { status?.agent ?? target.contact }
    private var sprites: [String: CloudStickerSprite] {
        status?.studioSprites ?? contact?.avatarSticker?.poses ?? [:]
    }

    private var canRefine: Bool {
        switch target {
        case .local(let profile, _, _): profile.petLookId != nil || draft != nil
        case .cloud: contact?.avatarUrl != nil || !sprites.isEmpty
        }
    }

    private var running: Bool { progress != nil || status?.isRunning == true }
    private var descriptionText: String? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Group {
                        if let image = design?.image ?? (status?.activeGeneration?.livePoses?[pose.rawValue] == nil ? cloudPreview.anchor : nil) {
                            AvatarDesignImage(data: image).frame(maxWidth: .infinity).frame(height: 290)
                        } else {
                            stage
                        }
                    }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                if let statusError {
                    Section {
                        Text(statusError).foregroundStyle(.red)
                        Button("Retry", systemImage: "arrow.clockwise") {
                            MobileHaptics.buttonTap()
                            refresh += 1
                        }
                    }
                } else {
                    if let error = contact?.avatarError {
                        Section { Text(error).foregroundStyle(.red) }
                    }
                    if let design {
                        AvatarDesignReview(design, localBuild: target.contact == nil, approve: { approve(design) }, edit: {
                            MobileHaptics.buttonTap()
                            prompt = design.prompt
                            localDesign = nil
                            cloudPreview.edit()
                        }).disabled(running)
                    } else if let run = status?.activeGeneration, running {
                        Section("Live Generation") {
                            Text(run.title).font(.headline)
                            if let detail = run.refinement ?? run.prompt { Text(detail) }
                            if run.format != "live2d" {
                                Text((run.designPlan ?? run.poses ?? []).map(AvatarDesign.title).joined(separator: ", "))
                            }
                        }
                    } else {
                        editor.disabled(running)
                    }
                }
                if status != nil {
                    Section {
                        NavigationLink("Generation History") {
                            if let status { history(status) }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Avatar Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { MobileHaptics.buttonTap(); dismiss() }
                }
                if design == nil, let draft, case .local(_, _, let use) = target {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save & Use") {
                            action.run("Saving to Mac…") {
                                let result = try await request(.save(lookID: draft.id))
                                guard result.avatarLookID == draft.id else { throw MobileAgentRequestError.failed("") }
                                _ = try? await request(.close)
                                use(draft)
                                dismiss()
                            }
                        }
                        .disabled(running)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { writing = false }
                }
            }
        }
        .overlay(alignment: .bottom) { progressOverlay }
        .interactiveDismissDisabled(action.status != nil)
        .flowcyCloudFeedback(action)
        .task(id: refresh) { await watchCloud() }
        .onAppear {
            if case .local(let profile, _, _) = target, !started { runLocal(.resume(referenceID: profile.petLookId)) }
        }
        .onDisappear { turn?.cancel() }
    }

    @ViewBuilder private var stage: some View {
        switch target {
        case .local(let profile, let original, _):
            let avatar = draft.map {
                MobileAgentAvatar(symbol: profile.symbol, colorHex: profile.colorHex, picture: nil,
                                  lookID: $0.id, sprite: $0.sprite, size: 76, key: original.key)
            } ?? original
            let preset = avatar.lookID.flatMap(MobilePetPreset.init(rawValue:))
            AvatarStage(avatar: avatar.source(previewRow: extras.firstIndex(of: pose.rawValue).map { 8 + $0 } ?? pose.row), tint: Color(hex: profile.colorHex),
                        frames: preset != nil ? 6 : avatar.sprite != nil ? 3 : 1,
                        available: nil, extras: extras, pose: $pose, refine: refineButton)
        case .cloud(let original):
            let current = status?.agent ?? original
            AvatarStage(avatar: current.avatarSource(api: cloud.cloudTransport as? CloudAgentClient,
                                                  previewPose: pose.rawValue, pack: status?.stickerPack, previewSprite: sprites[pose.rawValue]),
                        tint: .accentColor, frames: current.avatarLive2D != nil ? 120 : sprites[pose.rawValue]?.frameCount ?? 1,
                        available: current.avatarLive2D != nil ? Set(AvatarDesign.presets) : Set(sprites.keys), extras: current.avatarLive2D != nil ? [] : extras, pose: $pose, refine: refineButton)
        }
    }

    @ViewBuilder private var progressOverlay: some View {
        if let message = progress {
            HStack {
                ProgressView()
                Text(message)
                Button("Stop") {
                    MobileHaptics.buttonTap()
                    turn?.cancel()
                    progress = nil
                    action.run("Stopping…") { _ = try await request(.stop) }
                }
            }
            .padding().background(.regularMaterial, in: .capsule).padding()
        } else if let status, status.isRunning, statusError == nil {

            HStack {
                ProgressView()
                Text(status.progressLabel)
            }
            .padding().background(.regularMaterial, in: .capsule).padding()
        } else if contact != nil, status == nil, statusError == nil {
            ProgressView("Loading avatar…").padding().background(.regularMaterial, in: .rect(cornerRadius: 18)).padding()
        }
    }

    @ViewBuilder private var editor: some View {
        Live2DStudioGuide(ready: contact?.avatarLive2D != nil, localBuild: target.contact == nil)
        if let contact, let model = contact.avatarLive2D, let api = cloud.cloudTransport as? CloudAgentClient {
            Section { Live2DExportButton(model: model, api: api, agentID: contact.id) }
        }
        Section {
            TextField("Prompt", text: $prompt,
                      prompt: Text("Describe the character, outfit and style"),
                      axis: .vertical)
                .lineLimit(2...6)
                .focused($writing)
                .accessibilityIdentifier("avatar-prompt")
        }
        AvatarReferences(images: $references)
        if contact == nil {
            Section {
                NavigationLink("Generation Models") { modelOptions }
            }
        }
        Section {
            Button { generate() } label: {
                Label("Preview Front View", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("avatar-generate")
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .disabled((contact != nil && status == nil) || (contact == nil && descriptionText == nil && references.isEmpty && extras.isEmpty))
        }
    }

    private var modelOptions: some View {
        Form {
            Picker("Designer", selection: $designerKey) {
                Text("Mac Default").tag("")
                ForEach(state.desktopSettings?.modelSections ?? []) { section in
                    if section.provider != .flowcy {
                        Section(section.title) {
                            ForEach(section.models, id: \.key) { model in
                                Text(model.displayName).tag(model.key)
                            }
                        }
                    }
                }
            }
            .pickerStyle(.navigationLink)
            .onChange(of: designerKey) { MobileHaptics.buttonTap() }
            Picker("Image Model", selection: $imageKey) {
                Text("Mac Default").tag("")
                ForEach(imageModels.keys.sorted(), id: \.self) { key in
                    Text(imageModels[key] ?? key).tag(key)
                }
            }
            .pickerStyle(.navigationLink)
            .onChange(of: imageKey) { MobileHaptics.buttonTap() }
            if let catalogError {
                Section {
                    Text(catalogError).foregroundStyle(.red)
                    Button("Retry") { MobileHaptics.buttonTap(); catalogRevision += 1 }
                }
            }
        }
        .navigationTitle("Generation Models")
        .overlay {
            if loadingCatalog {
                ProgressView("Loading image models…").padding().background(.regularMaterial, in: .rect(cornerRadius: 18))
            }
        }
        .task(id: catalogRevision) {
            started = true
            loadingCatalog = true
            defer { loadingCatalog = false }
            do {
                let result = try await request(.imageModels)
                try Task.checkCancellation()
                imageModels = result.avatarImageModels ?? [:]
                if imageModels[imageKey] == nil { imageKey = "" }
                catalogError = result.avatarCatalogError
            } catch {
                if !Task.isCancelled { catalogError = error.localizedDescription }
            }
        }
    }

    private func history(_ snapshot: CloudAvatarStatus) -> some View {
        List(snapshot.history) { run in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(run.title).font(.headline)
                    Spacer()
                    if run.isCurrent { Text("Current").foregroundStyle(.tint) }
                }
                Text(run.stage.replacingOccurrences(of: "_", with: " ").capitalized)
                    .font(.caption).foregroundStyle(.secondary)
                if let detail = run.refinement ?? run.prompt { Text(detail) }
                if let error = run.error { Text(error).foregroundStyle(.red) }
                if run.designPlan == nil, !run.isCurrent, run.storageKey != nil, run.status == "succeeded" {
                    Button("Restore…") { MobileHaptics.buttonTap(); restore = run }
                        .disabled(running || statusError != nil)
                }
            }
        }
        .overlay {
            if snapshot.history.isEmpty {
                ContentUnavailableView("No Generations Yet", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Generation History")
        .confirmationDialog("Restore this avatar?", isPresented: Binding(
            get: { restore != nil }, set: { if !$0 { restore = nil } }
        ), presenting: restore) { run in
            Button("Restore Avatar") {
                guard let key = run.storageKey else { return }
                let id = snapshot.agent.id
                action.run("Restoring avatar…") {
                    try await cloud.changeCloudAvatar(for: id) { try await $0.restoreAvatar(agentId: id, storageKey: key) }
                    refresh += 1
                }
            }
        }
    }

    private func watchCloud() async {
        guard let id = target.contact?.id else { return }
        statusError = nil
        let session = cloud.cloudSession
        do {
            while !Task.isCancelled, session == cloud.cloudSession {
                let snapshot = try await cloud.cloudAvatarStatus(for: id)
                try Task.checkCancellation()
                let live = snapshot.activeGeneration?.livePoses ?? [:]
                if !live.isEmpty, live[pose.rawValue] == nil, let ready = live.keys.sorted().first {
                    pose = StudioPose(rawValue: ready)
                }
                for key in (Array(snapshot.studioSprites.keys) + (snapshot.review?.designPlan ?? snapshot.activeGeneration?.poses ?? [])).sorted()
                    where key.hasPrefix("custom-") && !extras.contains(key) { extras.append(key) }
                if let api = cloud.cloudTransport as? CloudAgentClient {
                    try await cloudPreview.update(snapshot, api: api)
                }
                status = snapshot
                try await Task.sleep(for: .seconds(snapshot.isRunning ? 2 : 8))
            }
        } catch {
            if !Task.isCancelled { statusError = error.localizedDescription }
        }
    }

    private var refineButton: AvatarRefineButton? {
        guard canRefine, !running else { return nil }
        return AvatarRefineButton(pose: pose.title(local: contact == nil), canRefinePose: contact?.avatarLive2D == nil && sprites[pose.rawValue] != nil) {
            generate(refinement: $0, single: $1)
        }
    }

    private func generate(refinement: String? = nil, single: Bool = false) {
        writing = false
        MobileHaptics.buttonTap()
        let text = refinement ?? descriptionText ?? (references.isEmpty ? nil : "Match the reference images.")
        switch target {
        case .cloud(let agent):
            let selected = single ? [pose.rawValue] : AvatarDesign.presets
            action.run("Preparing design…") {
                try await cloud.changeCloudAvatar(for: agent.id) {
                    try await $0.designAvatar(agentId: agent.id, poses: selected, prompt: refinement == nil ? text : nil,
                                              refinement: refinement, transparent: true, references: references,
                                              revise: cloudPreview.editingID, live2D: !single)
                }
                status = nil
                refresh += 1
            }
        case .local(let profile, _, _):
            let reference = refinement == nil ? nil : draft?.id ?? profile.petLookId
            runLocal(.design(prompt: text ?? "Preserve the current look.", referenceID: reference,
                             images: references, poses: [], single: nil))
        }
    }

    private func approve(_ design: AvatarDesign) {
        MobileHaptics.buttonTap()
        switch target {
        case .cloud(let agent):
            action.run(design.format == "live2d" ? "Starting Live2D build…" : "Queuing poses…") {
                try await cloud.changeCloudAvatar(for: agent.id) {
                    try await $0.approveAvatar(agentId: agent.id, designID: design.id)
                }
                cloudPreview.edit(revising: false)
                references = []
                pose = StudioPose(rawValue: design.poses.first ?? "idle")
                status = nil
                refresh += 1
            }
        case .local: runLocal(.approve(id: design.id))
        }
    }

    private func runLocal(_ command: AgentRequestPayload.AvatarCommand) {
        guard case .local(let profile, _, _) = target else { return }
        started = true
        progress = "Connecting to Mac…"
        turn = Task {
            defer { if !Task.isCancelled { progress = nil } }
            do {
                var result = try await request(command)
                while let message = result.avatarProgress {
                    progress = message
                    try await Task.sleep(for: .seconds(2))
                    result = try await request(.status)
                }
                try Task.checkCancellation()
                if let custom = result.avatarCustomPoses { extras = custom }
                if let plan = result.avatarDesign {
                    localDesign = plan
                    MobileHaptics.connected()
                } else if let id = result.avatarLookID,
                          let sprite = MobileAgentPictures.image(result.avatarSpritePNG, agentID: profile.id,
                                                                host: state.pairedDesktopPubkey) {
                    draft = MobileAvatarDraft(id: id, sprite: sprite)
                    localDesign = nil
                    references = []
                    prompt = ""
                    MobileHaptics.connected()
                } else if case .resume = command {
                    return
                } else {
                    throw MobileAgentRequestError.failed("The Mac returned an invalid preview.")
                }
            } catch {
                guard !Task.isCancelled else { return }
                action.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }

    private func request(_ command: AgentRequestPayload.AvatarCommand) async throws -> AgentResultPayload {
        guard case .local(let profile, let avatar, _) = target, state.pairedDesktopPubkey == avatar.key?.account else {
            throw MobileAgentRequestError.failed("Reconnect to the original Mac.")
        }
        var request = AgentRequestPayload(operation: .avatarStudio, agentID: profile.id)
        request.avatarSessionID = sessionID
        request.avatarCommand = command
        if case .design = command {
            request.avatarFormat = "live2d"
            request.avatarDesignerKey = designerKey.isEmpty ? nil : designerKey
            request.avatarImageKey = imageKey.isEmpty ? nil : imageKey
        }
        return try await state.performAgentRequest(request)
    }

}

private struct StudioPose: Hashable {
    let rawValue: String
    static let idle = StudioPose(rawValue: "idle")

    // The Mac's atlas order differs from the cloud pack order.
    var row: Int {
        ["idle", "working", "thinking", "resting", "wave", "walking", "happy", "surprised"].firstIndex(of: rawValue) ?? 0
    }

    func title(local: Bool) -> String {
        if local && rawValue == "thinking" { return "Waiting" }
        if local && rawValue == "surprised" { return "Failure" }
        return AvatarDesign.title(rawValue)
    }

    var icon: String {
        switch rawValue {
        case "idle": "figure.stand"
        case "working": "hammer"
        case "thinking": "ellipsis.bubble"
        case "wave": "hand.wave"
        case "happy": "face.smiling"
        case "surprised": "exclamationmark.bubble"
        case "walking": "figure.walk"
        case "resting": "moon.zzz"
        default: "sparkles"
        }
    }
}

private struct AvatarStage: View {
    let avatar: AgentAvatarSource
    let tint: Color
    let frames: Int
    let available: Set<String>?
    let extras: [String]
    @Binding var pose: StudioPose
    let refine: AvatarRefineButton?
    @State private var playing = true
    @State private var mirrored = false
    @State private var backdrop = 0
    @State private var frame = 0.0
    @Environment(\.dynamicTypeSize) private var typeSize

    private var colors: [Color] {
        switch backdrop {
        case 1: [.orange.opacity(0.2), .brown.opacity(0.45)]
        case 2: [.indigo, .black]
        default: [.mint.opacity(0.24), .indigo.opacity(0.32)]
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            Picker("Backdrop", selection: $backdrop) {
                Text("Studio").tag(0)
                Text("Desk").tag(1)
                Text("Midnight").tag(2)
            }
            .pickerStyle(.segmented)
            .onChange(of: backdrop) { MobileHaptics.buttonTap() }

            ZStack {
                RoundedRectangle(cornerRadius: 22)
                    .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                AgentManagementUI.AgentAvatarView(avatar: avatar, size: 156, tint: tint, animated: playing,
                                                  previewFrame: playing ? nil : Int(frame))
                    .scaleEffect(x: mirrored ? -1 : 1)
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
            }
            .frame(height: 204)
            .overlay(alignment: .bottom) {
                HStack {
                    Button("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                        MobileHaptics.buttonTap()
                        mirrored.toggle()
                    }
                    .accessibilityAddTraits(mirrored ? .isSelected : [])
                    Spacer()
                    refine
                    Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                        MobileHaptics.buttonTap()
                        playing.toggle()
                    }
                    .disabled(frames <= 1)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .labelStyle(.iconOnly)
                .padding(10)
            }
            if !playing, frames > 1 {
                HStack {
                    Slider(value: $frame, in: 0...Double(frames - 1), step: 1)
                        .accessibilityLabel("Animation frame")
                    Text("\(Int(frame) + 1)/\(frames)").font(.caption.monospacedDigit())
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: typeSize.isAccessibilitySize ? 2 : 4)) {
                ForEach((AvatarDesign.presets + extras).map(StudioPose.init(rawValue:)), id: \.self) { item in
                    let selected = pose == item
                    Button {
                        MobileHaptics.buttonTap()
                        frame = 0
                        pose = item
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: item.icon).frame(height: 20)
                            Text(item.title(local: available == nil)).font(.caption)
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background(selected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                                    in: .rect(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("avatar-pose-\(item.rawValue)")
                }
            }
            if let available, !available.contains(pose.rawValue) {
                Text("No \(pose.title(local: false).lowercased()) animation yet.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onChange(of: frames) { frame = 0 }
    }
}
