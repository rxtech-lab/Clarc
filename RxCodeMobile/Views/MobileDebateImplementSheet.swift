import RxCodeCore
import RxCodeSync
import SwiftUI

/// Chooses the plan version, model and thinking level, then asks the Mac to
/// approve the plan and start its implementation in a new thread.
struct MobileDebateImplementSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let sessionID: String
    let versions: [DebatePlanVersion]
    let onStart: (SessionSummary) -> Void

    @State private var versionID: UUID
    @State private var model: AgentModel?
    @State private var effort: String?
    @State private var sections: [AgentModelSection] = []
    @State private var modelPicker: MobileModelPickerSnapshot?
    @State private var loading = true
    @State private var starting = false
    @State private var error: String?

    init(sessionID: String, versions: [DebatePlanVersion], versionID: UUID, planner: AgentModel?,
         onStart: @escaping (SessionSummary) -> Void) {
        self.sessionID = sessionID
        self.versions = versions
        self.onStart = onStart
        _versionID = State(initialValue: versionID)
        _model = State(initialValue: planner)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Plan") {
                    Picker("Version", selection: $versionID) {
                        ForEach(Array(versions.enumerated().reversed()), id: \.element.id) { index, version in
                            Text("v\(index + 1) · \(version.title)").tag(version.id)
                        }
                    }
                    .accessibilityIdentifier("debate-implement-version")
                }
                Section {
                    modelPickerButton
                    if let model {
                        MobileTaskThinkingLevelRow(provider: model.provider, model: model.id, effort: effort) { effort = $0 }
                    }
                } header: {
                    Text("Agent")
                } footer: {
                    Text("Approves this version and starts a new thread on your Mac to implement it.")
                }
            }
            .navigationTitle("Implement Plan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { Task { await start() } }
                        .disabled(model == nil || loading)
                        .accessibilityIdentifier("debate-implement-start")
                }
            }
            .disabled(starting)
            .overlay {
                if starting || loading {
                    ProgressView(starting ? "Starting implementation…" : "Loading models…")
                        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .alert("Could Not Implement Plan", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .interactiveDismissDisabled(starting)
        .sheet(item: $modelPicker) { snapshot in
            MobileModelPicker(snapshot: snapshot, onSelect: selectModel)
                .mobileSheetPresentation([.large])
        }
        .task { await loadModels() }
    }

    private var modelPickerButton: some View {
        Button {
            MobileHaptics.buttonTap()
            modelPicker = MobileModelPickerSnapshot(
                sections: sections,
                selectedProvider: model?.provider,
                selectedModelID: model?.id
            )
        } label: {
            LabeledContent("Model") {
                HStack(spacing: 8) {
                    Text(model?.displayName ?? String(localized: "Choose a model"))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loading || sections.allSatisfy { $0.models.isEmpty })
        .accessibilityIdentifier("debate-implement-model")
    }

    private func selectModel(_ choice: AgentModel) {
        if choice.key != model?.key {
            let levels = state.desktopSettings?.reasoningLevels(for: choice.provider, model: choice.id) ?? []
            effort = levels.first { $0.id == effort }?.id
        }
        model = choice
    }

    private func loadModels() async {
        loading = true
        defer { loading = false }
        do {
            sections = try await state.autopilotSend(.debates, .debate, body: DebateRequest.models, as: [AgentModelSection].self)
            let models = sections.flatMap(\.models)
            // Keep the planner when the Mac still offers it.
            if let current = model, let match = models.first(where: { $0.key == current.key }) {
                model = match
            } else {
                model = models.first
            }
            if models.isEmpty { error = String(localized: "No coding models are available on the Mac.") }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func start() async {
        guard let model, !starting else { return }
        starting = true
        defer { starting = false }
        MobileHaptics.buttonTap()
        do {
            let request = DebateRequest.implement(sessionID: sessionID, versionID: versionID, model: model, effort: effort)
            let summary = try await state.autopilotSend(.debates, .debate, body: request, as: SessionSummary.self)
            state.upsertSessionSummary(summary)
            onStart(summary)
            dismiss()
        } catch {
            MobileHaptics.connectionError()
            self.error = error.localizedDescription
        }
    }
}
