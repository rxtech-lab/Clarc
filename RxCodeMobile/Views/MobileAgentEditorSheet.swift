import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileAgentEditorDraft: Identifiable {
    var profile: AgentProfile
    let isNew: Bool
    var id: UUID { profile.id }
}

/// Creates or edits one of the paired Mac's agents. Saving sends the profile
/// to the Mac, which owns the agent, and waits for it to confirm.
struct MobileAgentEditorSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(FlowcyAgentState.self) private var cloud
    @Environment(\.dismiss) private var dismiss
    let isNew: Bool
    let onSaved: (UUID) -> Void
    @State private var profile: AgentProfile
    /// Keep an existing custom Mac look available while previewing other appearances.
    private let originalPetLookId: String?
    @State private var studioDraft: MobileAvatarDraft?
    @State private var email: String?
    @State private var saving = false
    @State private var error: String?

    init(draft: MobileAgentEditorDraft, onSaved: @escaping (UUID) -> Void) {
        isNew = draft.isNew
        self.onSaved = onSaved
        _profile = State(initialValue: draft.profile)
        originalPetLookId = draft.profile.petLookId
    }

    private var modelSections: [AgentModelSection] { state.desktopSettings?.modelSections ?? [] }
    private var canSave: Bool { !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saving }

    private var avatar: MobileAgentAvatar {
        var avatar = MobileAgentAvatar(profile: profile, agent: state.agentHub.agent(id: profile.id), state: state, size: 76)
        if let studioDraft, studioDraft.id == profile.petLookId { avatar.sprite = studioDraft.sprite }
        return avatar
    }

    var body: some View {
        NavigationStack {
            Form {
                MobileAgentIdentitySection(name: $profile.name, email: email) {
                    avatar
                }

                Section("Appearance") {
                    MobileAvatarStudioButton(target: .local(profile, avatar) { draft in
                        studioDraft = draft
                        profile.petLookId = draft.id
                    })
                    Picker("Avatar", selection: $profile.petLookId) {
                        Text("Symbol").tag(nil as String?)
                        ForEach(MobilePetPreset.allCases, id: \.self) { pet in
                            Text(pet.name).tag(Optional(pet.rawValue))
                        }
                        if let originalPetLookId, MobilePetPreset(rawValue: originalPetLookId) == nil {
                            Text("Custom Pet").tag(Optional(originalPetLookId))
                        }
                        if let studioDraft {
                            Text("Studio Draft").tag(Optional(studioDraft.id))
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .accessibilityIdentifier("agent-avatar-picker")
                    .onChange(of: profile.petLookId) { _, _ in MobileHaptics.buttonTap() }
                    if profile.petLookId == nil {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 8)], spacing: 8) {
                            ForEach(AgentProfile.symbols, id: \.self) { symbol in
                                Button {
                                    MobileHaptics.buttonTap()
                                    profile.symbol = symbol
                                } label: {
                                    Image(systemName: symbol)
                                        .font(.system(size: 16))
                                        .frame(width: 40, height: 40)
                                        .background(
                                            RoundedRectangle(cornerRadius: 10).fill(
                                                profile.symbol == symbol
                                                    ? Color(hex: profile.colorHex).opacity(0.22)
                                                    : Color(.tertiarySystemFill)
                                            )
                                        )
                                        .foregroundStyle(profile.symbol == symbol ? Color(hex: profile.colorHex) : .primary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(symbol)
                                .accessibilityAddTraits(profile.symbol == symbol ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    HStack {
                        ForEach(AgentProfile.palette, id: \.self) { hex in
                            Button {
                                MobileHaptics.buttonTap()
                                profile.colorHex = hex
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 28, height: 28)
                                    .overlay {
                                        if profile.colorHex == hex {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel(hex)
                            .accessibilityAddTraits(profile.colorHex == hex ? .isSelected : [])
                        }
                    }
                }

                Section {
                    modelPicker
                    AgentFallbackSettings(profile: $profile, sections: modelSections)
                    Picker("Tone", selection: $profile.tone) {
                        ForEach(AgentTone.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    TextField("Role and standing instructions", text: $profile.instructions,
                              prompt: Text("What this agent is for and how it should work"), axis: .vertical)
                        .lineLimit(3...8)
                    TextField("Personality", text: $profile.personality,
                              prompt: Text("How it talks and behaves"), axis: .vertical)
                        .lineLimit(2...6)
                } header: {
                    Text("Behavior")
                } footer: {
                    Text("The first line of the instructions tells teammates what this agent is good at, so they know when to ask it for help.")
                }

                Section {
                    Picker("Voice mode", selection: $profile.voiceMode) {
                        ForEach(AgentVoiceMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .accessibilityIdentifier("agent-voice-mode")
                    .onChange(of: profile.voiceMode) { _, _ in MobileHaptics.buttonTap() }
                } header: {
                    Text("Voice Calls")
                } footer: {
                    if profile.voiceMode == .codexRealtime {
                        Text("Talk directly with Codex using live audio.")
                    } else {
                        Text("Your Mac transcribes your speech, sends it to this agent’s chat model, and reads its reply aloud.")
                    }
                }

                Section("Capabilities") {
                    Toggle("Notify This Phone", isOn: $profile.notifiesPhone)
                    Toggle("Call This Phone", isOn: $profile.callsPhone)
                        .accessibilityIdentifier("agent-calls-phone")
                        .onChange(of: profile.callsPhone) { _, _ in MobileHaptics.buttonTap() }
                    Toggle("Allow Computer Use", isOn: $profile.computerUse.isEnabled)
                    if profile.computerUse.isEnabled {
                        Picker("Computer Use", selection: $profile.computerUse.mode) {
                            ForEach(AgentComputerUseMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                    }
                }
            }
            .task(id: cloud.activeAccountID) {
                email = nil
                guard !isNew, let api = cloud.cloudTransport as? CloudAgentClient else { return }
                let info = try? await api.localMailbox(agentID: profile.id)
                if !Task.isCancelled { email = info?.mailbox?.address }
            }
            .navigationTitle(isNew ? "New Agent" : "Edit Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("agent-editor-save")
                }
            }
            .interactiveDismissDisabled(saving)
            .overlay {
                if saving {
                    ProgressView("Saving…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert("Could Not Save Agent", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    /// Every coding model the Mac offers: Claude, Codex and its ACP clients.
    private var modelPicker: some View {
        let models = modelSections.flatMap(\.models)
        let currentKey = profile.agent.model.map { AgentModel.key(for: $0, provider: profile.agent.provider ?? .claudeCode) }
        let currentIsListed = models.contains { $0.provider == profile.agent.provider && $0.id == profile.agent.model }
        return Picker("Model", selection: Binding(get: {
            models.first { $0.provider == profile.agent.provider && $0.id == profile.agent.model }?.key ?? currentKey ?? ""
        }, set: { key in
            guard let model = models.first(where: { $0.key == key }) else {
                if key.isEmpty { profile.agent = TaskAgentConfig() }
                return
            }
            // Effort and permission levels differ per model; the Mac falls back to its defaults.
            profile.agent = TaskAgentConfig(provider: model.provider, model: model.id)
        })) {
            Text("Workspace Default").tag("")
            if !currentIsListed, let currentKey, let model = profile.agent.model {
                Text(model).tag(currentKey)
            }
            ForEach(modelSections) { section in
                Section(section.title) {
                    ForEach(section.models, id: \.key) { Text($0.displayName).tag($0.key) }
                }
            }
        }
        .pickerStyle(.navigationLink)
    }

    private func save() {
        guard canSave else { return }
        MobileHaptics.buttonTap()
        saving = true
        var payload = profile
        payload.name = payload.name.trimmingCharacters(in: .whitespacesAndNewlines)
        payload.updatedAt = .now
        Task {
            do {
                let result = try await state.performAgentRequest(
                    .init(operation: isNew ? .createAgent : .updateAgent, agent: payload, agentID: payload.id)
                )
                MobileHaptics.connected()
                onSaved(result.agentID ?? payload.id)
                saving = false
                dismiss()
            } catch {
                saving = false
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }
}

struct MobileAgentIdentitySection<Avatar: View>: View {
    @Binding var name: String
    let email: String?
    @ViewBuilder let avatar: () -> Avatar

    var body: some View {
        Section {
            VStack(spacing: 10) {
                avatar()
                TextField("Name", text: $name, prompt: Text("Researcher, Planner, Inbox Helper…"))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("agent-editor-name")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            AgentProfileEmail(address: email)
        }
    }
}
