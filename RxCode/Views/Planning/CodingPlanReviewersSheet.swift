import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct CodingPlanReviewersSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let room: CodingPlanRoom
    let updateHost: (AgentModel?) throws -> Void
    let addReviewer: (CodingPlan.Reviewer) throws -> Void
    let updateReviewer: (CodingPlan.Reviewer) throws -> Void
    @State private var editingReviewer: CodingPlan.Reviewer?
    @State private var editingHost = false
    @State private var addingReviewer = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Host") {
                    participant(room.plan.configuration.host, symbol: "person.wave.2", editLabel: "Edit Host",
                                identifier: "coding-plan-edit-host") { editingHost = true }
                    if room.plan.configuration.hostOverride == nil {
                        Text("Uses the planner model").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(room.plan.configuration.reviewers.enumerated()), id: \.element.id) { index, reviewer in
                    Section {
                        participant(reviewer.model, symbol: "person.crop.circle", editLabel: "Edit Reviewer",
                                    identifier: "coding-plan-edit-reviewer-\(index)") { editingReviewer = reviewer }
                        if !reviewer.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            MarkdownContentView(text: reviewer.prompt, style: .rxCodeCompact)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } header: {
                        HStack {
                            Text("Reviewer \(index + 1)")
                            Spacer()
                            Text(status(for: index)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Debate Participants")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if room.canEditParticipants {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add Reviewer…", systemImage: "plus") { addingReviewer = true }
                            .accessibilityIdentifier("coding-plan-add-reviewer")
                    }
                }
            }
        }
        .frame(minWidth: 440, idealWidth: 520, minHeight: 360, idealHeight: 480, maxHeight: .infinity)
        .sheet(isPresented: $editingHost) {
            DebateHostSheet(host: room.plan.configuration.hostOverride, planner: room.plan.configuration.planner,
                            sections: appState.codingModelSections, save: updateHost)
                .frame(minWidth: 420, idealWidth: 480, minHeight: 380, idealHeight: 480, maxHeight: .infinity)
        }
        .sheet(item: $editingReviewer) { reviewer in
            CodingPlanReviewerSheet(reviewer: reviewer, title: "Edit Reviewer", save: updateReviewer)
        }
        .sheet(isPresented: $addingReviewer) {
            CodingPlanReviewerSheet(reviewer: .init(model: room.plan.configuration.planner, prompt: ""),
                                    title: "Add Reviewer", save: addReviewer)
        }
    }

    private func participant(_ model: AgentModel, symbol: String, editLabel: LocalizedStringKey,
                             identifier: String, edit: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
                .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName).font(.headline)
                Text(providerLabel(for: model)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if room.canEditParticipants {
                Button("Edit", action: edit)
                    .accessibilityLabel(editLabel)
                    .accessibilityIdentifier(identifier)
            }
        }
        .padding(.vertical, 2)
    }

    private func providerLabel(for model: AgentModel) -> String {
        let provider = model.provider.displayNameText
        guard model.provider == .acp, let clientID = AppState.splitACPModelKey(model.id)?.clientId else { return provider }
        let client = appState.acpClients.first { $0.id == clientID }?.displayName ?? clientID
        return "\(provider) · \(client)"
    }

    private func status(for index: Int) -> LocalizedStringKey {
        if index < room.plan.completedReviewerCount { return "Reviewed" }
        if room.runID != nil, room.plan.nextStep == .review(index) { return "Reviewing" }
        return "Queued"
    }
}
