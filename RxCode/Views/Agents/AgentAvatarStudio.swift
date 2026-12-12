import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct AgentAvatarStudio: View {
    private enum Target {
        case cloud(CloudAgentContact, CloudAgentClient, () async -> Void)
        case local(AgentProfile, PetLookCreationSession, (PetLook) throws -> Void)
    }

    private let target: Target
    private static let poses = ["idle", "working", "thinking", "wave", "happy", "surprised", "walking", "resting"]
    @Environment(\.dismiss) private var dismiss
    @State private var pose = "idle"
    @State private var replay = UUID()
    @State private var playing = true
    @State private var mirrored = false
    @State private var backdrop = "Studio"
    @State private var frame = 0.0
    @State private var prompt = ""
    @State private var refine = false
    @State private var transparent = true
    @State private var pack = 4
    @State private var status: CloudAvatarStatus?
    @State private var restore: CloudAvatarStatus.Run?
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
        _refine = State(initialValue: session.draft != nil)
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
        status?.agent.avatarSticker?.poses ?? status?.stickerPack?.poses ?? [:]
    }

    private var frameCount: Int {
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
                    editor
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
                if case .local(_, let session, let save) = target, let draft = session.draft,
                   !PetController.shared.looks.isBuiltin(draft.id) {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save & Use") {
                            do { try save(draft); dismiss() }
                            catch { action.error = error.localizedDescription }
                        }
                        .disabled(session.isRunning)
                    }
                }
            }
            .frame(minHeight: 600, idealHeight: 700, maxHeight: .infinity)
        }
        .task(id: revision) { await watchStatus() }
        .onDisappear { turn?.cancel(); local?.close() }
        .onChange(of: local?.preview.replay) {
            guard let preview = local?.preview else { return }
            pose = Self.poses.first { motion(for: $0) == preview.motion } ?? "idle"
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
            .controlSize(.regular)
            canvas
            if !playing && frameCount > 1 {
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
            posePicker
        }
    }

    private var canvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(LinearGradient(colors: backdropColors, startPoint: .topLeading, endPoint: .bottomTrailing))
            preview
                .scaleEffect(x: mirrored ? -1 : 1, y: 1)
                .padding(24)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.separator, lineWidth: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) { progress.padding(14) }
        .overlay(alignment: .bottomLeading) {
            Label(poseTitle(pose), systemImage: poseIcon(pose))
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.thinMaterial, in: .capsule)
                .padding(14)
        }
    }

    private var posePicker: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
            ForEach(Self.poses, id: \.self) { item in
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
        local != nil ? local?.draft != nil : sprites[item] != nil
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
        return item.capitalized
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
            if let look = session.draft {
                let state = previewState
                PetSpriteView(character: look.character, state: state, size: 230,
                              isAnimationActive: playing, previewFrameIndex: playing ? nil : Int(frame),
                              previewMouthOpen: session.preview.mouth == .automatic ? nil : session.preview.mouth == .open)
                    .id("\(look.id)-\(pose)-\(replay)")
            } else {
                AgentAvatarView(agent: profile, size: 170, animated: playing, showsStatus: false)
            }
        case .cloud(let contact, let api, _):
            if let sprite = sprites[pose] {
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
                        Text("Describe the look on the right, then generate to animate this pose.")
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
        if let session = local, session.isRunning {
            HStack {
                ProgressView().controlSize(.small)
                Text(session.status)
                Button("Stop") { turn?.cancel(); session.cancel() }
            }
            .padding(10).background(.regularMaterial, in: .capsule)
        } else if let status, status.isRunning, statusError == nil {
            let stage = status.activeGeneration?.stage ?? status.agent.avatarStatus
            HStack {
                ProgressView().controlSize(.small)
                Text(stage.replacingOccurrences(of: "_", with: " ").capitalized)
            }
            .padding(10).background(.regularMaterial, in: .capsule)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    @ViewBuilder private var editor: some View {
        Section {
            if local?.draft != nil || status?.agent.avatarUrl != nil || !sprites.isEmpty {
                Picker("Mode", selection: $refine) {
                    Text("Create").tag(false)
                    Text("Refine").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
                .onChange(of: refine) { prompt = refine ? "" : status?.agent.avatarPrompt ?? "" }
            }
            TextField("Prompt", text: $prompt,
                      prompt: Text(refine ? "Describe your changes" : "Describe the character, outfit and style"),
                      axis: .vertical)
                .labelsHidden()
                .lineLimit(4...8)
        } header: {
            Text(refine ? "Refine" : "Appearance")
        } footer: {
            Text(refine ? "Changes are applied on top of the current avatar."
                        : "Mention species, colors, outfit and art style for the best results.")
        }
        switch target {
        case .cloud(let agent, let api, let updated):
            Section("Options") {
                Picker("Poses", selection: $pack) {
                    Text("\(poseTitle(pose)) only").tag(1)
                    Text("Core poses · 4").tag(4)
                    Text("All poses · 8").tag(8)
                }
                if pack == 4 {
                    Text("Idle, working, thinking and wave").font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Transparent background", isOn: $transparent)
            }
            Section {
                Button {
                    let poses = pack == 1 ? [pose] : Array(Self.poses.prefix(pack))
                    action.perform("Queuing animation…") {
                        _ = try await api.createStickerPack(agentId: agent.id, poses: poses,
                            prompt: refine ? nil : cloudOptional(prompt), refinement: refine ? cloudOptional(prompt) : nil,
                            transparent: transparent)
                        if !poses.contains(pose) { pose = poses[0] }
                        frame = 0
                        status = nil
                        revision += 1
                        await updated()
                    }
                } label: {
                    Label(refine ? "Refine Avatar" : "Generate Avatar", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(status?.isRunning != false || statusError != nil || (refine && cloudOptional(prompt) == nil))
            }
        case .local(_, let session, _):
            Section("Options") {
                PetLookAgentMenu(session: session).disabled(session.isRunning)
                LocalAvatarModels(session: session).disabled(session.isRunning)
            }
            Section {
                Button {
                    let text = prompt
                    let request = refine ? text : "Create a new character from scratch with all eight poses. \(text)"
                    turn = Task {
                        await session.send(request, controller: .shared)
                        if session.error == nil, !Task.isCancelled, session.draft != nil {
                            refine = true
                            prompt = ""
                        }
                    }
                } label: {
                    Label(refine ? "Refine Avatar" : "Generate Avatar", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(session.isRunning || cloudOptional(prompt) == nil)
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
                    if !run.isCurrent, run.storageKey != nil, run.status == "succeeded" {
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
                let wasRunning = status?.isRunning == true || revision > 0 ||
                    snapshot.agent.avatarUpdatedAt != contact.avatarUpdatedAt
                status = snapshot
                if !snapshot.isRunning {
                    if wasRunning { await updated() }
                    return
                }
                try await Task.sleep(for: .seconds(2))
            }
        } catch {
            if !Task.isCancelled { statusError = error.localizedDescription }
        }
    }
}

private struct LocalAvatarModels: View {
    @Environment(AppState.self) private var appState
    @Bindable var session: PetLookCreationSession
    @State private var models: [FlowcyMediaModel] = []

    var body: some View {
        MediaModelMenu(kind: .image, selection: $session.imageSelection, appState: appState, cloudModels: models)
            .task {
                guard appState.rxAuth.isAuthenticated else { return }
                do { models = try await FlowcyMediaClient(auth: appState.rxAuth).allModels() }
                catch { if !Task.isCancelled { session.error = error.localizedDescription } }
            }
    }
}

/// Error callout for the studio side panel. Server error codes such as
/// `GOOGLE_AI_NOT_CONFIGURED` are shown as a readable sentence with the code underneath.
private struct StudioErrorRow: View {
    let message: String

    static func isCode(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
    }

    static func friendly(_ text: String) -> String {
        guard isCode(text) else { return text }
        if text.hasSuffix("_NOT_CONFIGURED") {
            return "Avatar generation isn't configured on the server yet."
        }
        let words = text.split(separator: "_").map { $0.count <= 2 ? String($0) : $0.lowercased() }
        let sentence = words.joined(separator: " ")
        return sentence.prefix(1).uppercased() + sentence.dropFirst() + "."
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.friendly(message))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if Self.isCode(message) {
                    Text(message)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .accessibilityElement(children: .combine)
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
