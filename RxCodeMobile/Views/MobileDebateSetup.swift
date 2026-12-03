import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileDebateSetup: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    enum Action {
        case create((String) -> Void)
        case configure((PlanConfiguration) -> Void)
    }

    let initialAgent: TaskAgentConfig
    let action: Action
    private var configuring: Bool {
        if case .configure = action { return true }
        return false
    }

    init(projectID: UUID, goal: Binding<String> = .constant(""), agent: TaskAgentConfig, action: Action) {
        self.projectID = projectID
        self.initialAgent = agent
        self.action = action
        _goal = goal
    }

    @State private var debateID = UUID()
    @Binding private var goal: String
    @State private var sections: [AgentModelSection] = []
    @State private var planner: AgentModel?
    @State private var host: AgentModel?
    @State private var reviewers: [DebateReviewer] = []
    @State private var editing: DebateReviewer?
    @State private var loading = true
    @State private var starting = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if !configuring {
                    Section("Planning request") {
                        TextField("What should the plan cover?", text: $goal, axis: .vertical)
                            .lineLimit(3...8)
                            .accessibilityIdentifier("debate-goal")
                    }
                }
                Section("Debate host") {
                    Picker("Planner", selection: $planner) { choices }
                    Picker("Host", selection: $host) {
                        Text("Use planner").tag(nil as AgentModel?)
                        choices
                    }
                }
                Section("Reviewers") {
                    ForEach(reviewers) { reviewer in
                        Button(reviewer.model.displayName) {
                            MobileHaptics.buttonTap()
                            editing = reviewer
                        }
                    }
                    Button("Add Reviewer", systemImage: "person.badge.plus") {
                        guard let planner else { return }
                        MobileHaptics.buttonTap()
                        editing = DebateReviewer(model: planner, prompt: "")
                    }
                    .disabled(planner == nil)
                }
            }
            .navigationTitle("Plan Mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(configuring ? "Save" : "Start Debate") { Task { await submit() } }
                        .disabled(planner == nil || reviewers.isEmpty || (!configuring && goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .disabled(starting || loading)
            .overlay {
                if starting || loading {
                    ProgressView(starting ? "Starting debate…" : "Loading models…")
                        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .sheet(item: $editing) { reviewer in
                DebateReviewerSheet(reviewer: reviewer, sections: sections, existing: reviewers.count > 1 && reviewers.contains { $0.id == reviewer.id }) { updated in
                    if let index = reviewers.firstIndex(where: { $0.id == reviewer.id }) {
                        if let updated { reviewers[index] = updated } else { reviewers.remove(at: index) }
                    } else if let updated { reviewers.append(updated) }
                }
            }
            .alert("Debate unavailable", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                if planner == nil { Button("Retry") { Task { await loadModels() } } }
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
        .interactiveDismissDisabled(starting)
        .task { await loadModels() }
    }

    @ViewBuilder private var choices: some View {
        ForEach(sections) { section in
            Section(section.title) {
                ForEach(section.models, id: \.key) { Text($0.displayName).tag(Optional($0)) }
            }
        }
    }

    private func loadModels() async {
        loading = true
        defer { loading = false }
        do {
            sections = try await state.autopilotSend(.debates, .debate, body: DebateRequest.models, as: [AgentModelSection].self)
            try Task.checkCancellation()
            let models = sections.flatMap(\.models)
            planner = models.first { $0.provider == initialAgent.provider && $0.id == initialAgent.model } ?? models.first {
                $0.provider == state.desktopSettings?.selectedAgentProvider && $0.id == state.desktopSettings?.selectedModel
            } ?? models.first
            if let planner {
                host = models.first { $0.key == initialAgent.planHost?.key }
                reviewers = initialAgent.planReviewers?.map { reviewer in
                    var updated = reviewer
                    if let match = models.first(where: { $0.key == reviewer.model.key }) { updated.model = match }
                    return updated
                } ?? [.init(model: planner, prompt: "Review feasibility, edge cases, and verification.")]
            } else { error = "No coding models are available on the Mac." }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func submit() async {
        guard let planner, !starting, !reviewers.isEmpty else { return }
        if case let .configure(save) = action {
            MobileHaptics.buttonTap()
            save(.init(planner: planner, hostOverride: host, reviewers: reviewers))
            dismiss()
            return
        }
        guard case let .create(onCreate) = action else { return }
        starting = true
        MobileHaptics.buttonTap()
        defer { starting = false }
        do {
            await state.waitForPendingBranchOps()
            let request = DebateRequest.create(id: debateID, projectID: projectID, goal: goal, planner: planner, host: host, reviewers: reviewers)
            let summary = try await state.autopilotSend(.debates, .debate, body: request, as: SessionSummary.self)
            state.upsertSessionSummary(summary)
            onCreate(summary.id)
            dismiss()
        } catch {
            MobileHaptics.connectionError()
            self.error = error.localizedDescription
        }
    }
}

struct DebateReviewerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var reviewer: DebateReviewer
    let sections: [AgentModelSection]
    let existing: Bool
    let save: (DebateReviewer?) async throws -> Void
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Picker("Model", selection: $reviewer.model) {
                    ForEach(sections) { section in
                        Section(section.title) {
                            ForEach(section.models, id: \.key) { Text($0.displayName).tag($0) }
                        }
                    }
                }
                TextField("Review instructions", text: $reviewer.prompt, axis: .vertical)
                if existing {
                    Button("Remove Reviewer", role: .destructive) { finish(nil) }
                }
            }
            .navigationTitle("Reviewer")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { finish(reviewer) } }
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .overlay { if saving { ProgressView("Saving reviewer…").padding().background(.regularMaterial) } }
        .alert("Couldn’t Save Reviewer", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func finish(_ value: DebateReviewer?) {
        MobileHaptics.buttonTap()
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await save(value)
                dismiss()
            } catch {
                MobileHaptics.connectionError()
                self.error = error.localizedDescription
            }
        }
    }
}
