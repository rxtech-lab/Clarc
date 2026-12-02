import RxCodeCore
import RxCodeSync
import SwiftUI

/// Asks which paired Mac runs a task before it enters a chat column. The
/// choice is remembered on the task, so its card can open the session there.
struct MobileTaskRunDeviceSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let request: MobileTaskRunRequest

    @State private var planAgent: TaskAgentConfig
    @State private var showingPlanSetup = false

    init(request: MobileTaskRunRequest) {
        self.request = request
        _planAgent = State(initialValue: request.task.agent)
    }

    @State private var selectedID: String?
    @State private var modelSections: [AgentModelSection] = []
    @State private var selectedModel: AgentModel?
    @State private var selectedEffort: String?
    @State private var loadedDesktopID: String?
    @State private var progressMessage: String?
    @State private var errorMessage: String?

    private var board: TaskBoard { state.taskBoard(for: request.task.projectId) }

    private var selectedDesktop: PairedDesktop? {
        state.pairedDesktops.first { $0.id == selectedID && state.canRunTasks(on: $0) }
    }

    private var isWorking: Bool { progressMessage != nil }

    var body: some View {
        List {
            Section {
                LabeledContent("Task", value: request.task.title.isEmpty ? String(localized: "Untitled Task") : request.task.title)
                LabeledContent("Column", value: board.column(for: request.status).name)
            }

            Section {
                ForEach(state.pairedDesktops) { desktop in
                    desktopRow(desktop)
                }
            } header: {
                Text("Paired Macs")
            } footer: {
                Text(state.usesCloudTasks
                     ? "The Mac must have this project open. Tap the card later to open its session on that Mac."
                     : "Tasks on this board run on the Mac it belongs to. Tap the card later to open its session.")
            }

            Section {
                Toggle("Plan mode", isOn: Binding(get: { planAgent.planMode }, set: { enabled in
                    MobileHaptics.buttonTap()
                    if enabled { showingPlanSetup = true } else { planAgent.planMode = false }
                }))
                .disabled(loadedDesktopID == nil)
                if planAgent.planMode {
                    Button("Configure Planner and Reviewers…") {
                        MobileHaptics.buttonTap()
                        showingPlanSetup = true
                    }
                    .disabled(loadedDesktopID == nil)
                } else {
                    NavigationLink {
                        modelPicker
                    } label: {
                        LabeledContent("Model", value: selectedModel?.displayName ?? String(localized: "Choose a Model"))
                    }
                    .disabled(loadedDesktopID != selectedID)
                    .accessibilityIdentifier("task-run-model-picker")
                    if let model = selectedModel, loadedDesktopID == selectedID {
                        MobileTaskThinkingLevelRow(provider: model.provider, model: model.id, effort: selectedEffort) { effort in
                            selectedEffort = effort
                            MobileModelPreferences.remember(provider: model.provider, model: model.id, effort: effort)
                        }
                    }
                }
                if loadedDesktopID == nil, !isWorking {
                    Button("Reload Models") {
                        MobileHaptics.buttonTap()
                        Task { await loadModels() }
                    }
                }
            } header: {
                Text("Agent")
            }

            if state.usesCloudTasks && !planAgent.planMode {
                Section {
                    Button("Run on First Available Mac") {
                        moveOnly()
                    }
                    .accessibilityIdentifier("task-run-device-move-only")
                } footer: {
                    Text("The first Mac with this project open picks the task up. Other Macs leave it alone and show where it runs.")
                }
            }
        }
        .navigationTitle("Run on Mac")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    MobileHaptics.buttonTap()
                    dismiss()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Run") { run() }
                    .disabled(selectedDesktop == nil || (planAgent.planMode ? !planAgent.hasPlanParticipants : selectedModel == nil) || loadedDesktopID != selectedID)
                    .accessibilityIdentifier("task-run-device-confirm")
            }
        }
        .disabled(isWorking)
        .overlay {
            if let progressMessage {
                ProgressView(progressMessage)
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .interactiveDismissDisabled(isWorking)
        .onAppear {
            if selectedID == nil { selectedID = state.defaultRunDesktop()?.id }
        }
        .task(id: selectedID) {
            await loadModels()
        }
        .sheet(isPresented: $showingPlanSetup) {
            MobileDebateSetup(projectID: request.task.projectId, agent: runAgent, action: .configure {
                planAgent.configurePlan($0)
                selectedModel = $0.planner
                selectedEffort = planAgent.effort
            })
            .mobileSheetPresentation([.large])
        }
        .mobileTaskErrorAlert($errorMessage)
    }

    private func desktopRow(_ desktop: PairedDesktop) -> some View {
        let canRun = state.canRunTasks(on: desktop)
        return Button {
            selectedID = desktop.id
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.title3)
                    .foregroundStyle(canRun ? Color.accentColor : .secondary)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(desktop.displayName)
                        .foregroundStyle(canRun ? .primary : .secondary)
                    subtitle(for: desktop, canRun: canRun)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selectedID == desktop.id && canRun {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canRun)
        .accessibilityIdentifier("task-run-device-\(desktop.pubkeyHex.prefix(12))")
    }

    private func subtitle(for desktop: PairedDesktop, canRun: Bool) -> Text {
        if desktop.id == state.activePairedDesktop?.id {
            return state.isDesktopTaskSyncReady ? Text("Connected") : Text("Current Mac")
        }
        if !canRun {
            return Text("Has its own task board")
        }
        if let lastSeen = desktop.lastSeen {
            return Text("Last seen \(lastSeen, style: .relative) ago")
        }
        return Text("Switches to this Mac")
    }

    private var modelPicker: some View {
        List {
            ForEach(modelSections) { section in
                Section(section.title) {
                    ForEach(section.models, id: \.key) { model in
                        Button {
                            if selectedModel?.key != model.key {
                                let levels = state.desktopSettings?.reasoningLevels(for: model.provider, model: model.id) ?? []
                                selectedEffort = levels.first { $0.id == selectedEffort }?.id
                            }
                            selectedModel = model
                            MobileModelPreferences.remember(provider: model.provider, model: model.id, effort: selectedEffort)
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            HStack {
                                Text(model.displayName)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selectedModel?.key == model.key {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
        }
        .overlay {
            if modelSections.flatMap(\.models).isEmpty {
                ContentUnavailableView("No Models Available", systemImage: "cpu", description: Text("Enable an agent on this Mac, then try again."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Choose a Model")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Switching Macs clears the previous catalogue. Only show models after
    /// the chosen Mac has delivered its own settings snapshot.
    private func loadModels() async {
        // Keep the choice when returning from the model selection page.
        if let selectedID, loadedDesktopID == selectedID { return }
        loadedDesktopID = nil
        modelSections = []
        selectedModel = nil
        selectedEffort = nil
        guard let desktop = selectedDesktop else { return }
        progressMessage = String(localized: "Loading models from \(desktop.displayName)…")
        defer { progressMessage = nil }
        do {
            try await state.activateDesktop(desktop)
            try Task.checkCancellation()
            guard state.activePairedDesktop?.id == desktop.id, let settings = state.desktopSettings else {
                throw AutopilotRemoteError.server(String(localized: "This Mac hasn't shared its models yet. Reconnect and try again."))
            }
            modelSections = state.taskModelSections
            let models = modelSections.flatMap(\.models)
            var agent = planAgent
            if !agent.isAssigned, let remembered = MobileModelPreferences.selection(in: settings),
               models.contains(where: { $0.provider == remembered.provider && $0.id == remembered.model }) {
                agent = remembered
            }
            selectedEffort = agent.effort
            let provider = agent.provider ?? settings.selectedAgentProvider
            let modelID = agent.model.flatMap { $0.isEmpty ? nil : $0 }
                ?? (provider == settings.selectedAgentProvider ? settings.selectedModel : nil)
            if let modelID, !modelID.isEmpty {
                // Preserve the assignment even while a dynamic catalogue is incomplete.
                let model = models.first { $0.provider == provider && $0.id == modelID }
                    ?? AgentModel(provider: provider, id: modelID, displayName: modelID)
                selectedModel = model
                if !models.contains(where: { $0.key == model.key }) {
                    modelSections.append(AgentModelSection(
                        id: "assigned-model", title: provider.displayNameText,
                        provider: provider, models: [model]
                    ))
                }
            } else {
                selectedModel = models.first { $0.provider == provider }
            }
            loadedDesktopID = desktop.id
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private var runAgent: TaskAgentConfig {
        var agent = planAgent
        if !agent.planMode {
            agent.provider = selectedModel?.provider
            agent.model = selectedModel?.id
            agent.effort = selectedEffort
        }
        return agent
    }

    private func run() {
        guard let desktop = selectedDesktop, loadedDesktopID == desktop.id else { return }
        MobileHaptics.buttonTap()
        progressMessage = String(localized: "Starting on \(desktop.displayName)…")
        Task {
            defer { progressMessage = nil }
            do {
                try await state.runTask(request.task, to: request.status, sortIndex: request.sortIndex, on: desktop, agent: runAgent)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func moveOnly() {
        MobileHaptics.buttonTap()
        progressMessage = String(localized: "Moving task…")
        Task {
            defer { progressMessage = nil }
            do {
                try await state.moveTask(request.task, to: request.status, sortIndex: request.sortIndex)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }
}

/// Presents the Mac picker while `request` is non-nil.
struct MobileTaskRunDevicePicker: ViewModifier {
    @EnvironmentObject private var state: MobileAppState
    @Binding var request: MobileTaskRunRequest?

    func body(content: Content) -> some View {
        content.sheet(item: $request) { request in
            NavigationStack {
                MobileTaskRunDeviceSheet(request: request)
                    .environmentObject(state)
            }
            .mobileSheetPresentation([.large])
        }
    }
}

extension View {
    func mobileTaskRunDevicePicker(_ request: Binding<MobileTaskRunRequest?>) -> some View {
        modifier(MobileTaskRunDevicePicker(request: request))
    }
}
