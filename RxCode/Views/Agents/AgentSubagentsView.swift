import RxCodeCore
import SwiftUI

/// Every helper the agent assigned work to, in any project, newest first.
/// Selecting one opens the thread it works in.
struct AgentSubagentsView: View {
    @Environment(AppState.self) private var state
    @Environment(WindowState.self) private var window
    let agent: AgentProfile
    /// Opens one of the agent's own threads inside the agent's page.
    let openThread: (String) -> Void
    @State private var inspecting: AgentJob?
    @State private var retrying: AgentJob?
    @State private var cancelling: AgentJob?
    @State private var status: String?

    private var assignments: [AgentJob] { state.agentJobs(for: agent.id).filter(\.isAssignment) }

    var body: some View {
        let all = assignments
        let active = all.filter(\.status.isActive)
        let ended = all.filter { !$0.status.isActive }
        Group {
            if all.isEmpty {
                ContentUnavailableView(
                    "No Subagents Yet",
                    systemImage: "person.2.wave.2",
                    description: Text("When you ask \(agent.displayName) to get something done, the helpers doing the work appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if !active.isEmpty { section("Active", jobs: active) }
                        if !ended.isEmpty { section("Completed", jobs: ended) }
                    }
                    .padding(20)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .sheet(item: $inspecting) { job in
            AgentJobDetailSheet(jobId: job.id) { open($0) }
        }
        .alert("Send This Again?", isPresented: presence($retrying), presenting: retrying) { job in
            Button("Send Again") { state.retryUnconfirmedDelivery(jobID: job.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The helper may already have acted on this message. Sending it again could repeat a command or a pull request. Open the thread to check first.")
        }
        .confirmationDialog("Cancel this assignment?", isPresented: presence($cancelling), presenting: cancelling) { job in
            Button("Cancel Assignment", role: .destructive) { cancel(job) }
            Button("Keep Working", role: .cancel) {}
        } message: { job in
            Text(state.assignmentPresentation(job).phase == .waiting
                ? "It is removed from the thread’s queue. The thread’s current work continues."
                : "The helper stops, and its later checks are cleared.")
        }
        .overlay { if let status { PetActionStatusOverlay(message: status).allowsHitTesting(false) } }
    }

    private func presence(_ item: Binding<AgentJob?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func section(_ title: LocalizedStringKey, jobs: [AgentJob]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(jobs) { job in
                    AgentAssignmentRow(job: job, presentation: state.assignmentPresentation(job)) { open(job) }
                        .contextMenu { actions(for: job) }
                    if job.id != jobs.last?.id { ClaudeThemeDivider().padding(.leading, 44) }
                }
            }
            .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium).fill(ClaudeTheme.surfacePrimary))
            .overlay(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium).strokeBorder(ClaudeTheme.borderSubtle))
        }
    }

    @ViewBuilder
    private func actions(for job: AgentJob) -> some View {
        if job.sessionKey != nil { Button("Open Thread") { open(job) } }
        Button("Show Details…") { inspecting = job }
        if job.unconfirmedDelivery != nil { Button("Send Again…") { retrying = job } }
        if job.status.isActive {
            Divider()
            Button("Cancel Assignment…", role: .destructive) { cancelling = job }
        }
    }

    private func open(_ job: AgentJob) {
        guard let key = job.sessionKey else { inspecting = job; return }
        let sessionID = state.resolveCurrentSessionId(key)
        // A deleted thread still has its details and the reason monitoring ended.
        guard state.allSessionSummaries.contains(where: { $0.id == sessionID }) else { inspecting = job; return }
        open(sessionID)
    }

    private func open(_ sessionID: String) {
        guard let summary = state.allSessionSummaries.first(where: { $0.id == sessionID }) else { return }
        if agent.owns(projectId: summary.projectId) {
            openThread(sessionID)
        } else {
            state.selectSession(id: sessionID, in: window)
        }
    }

    private func cancel(_ job: AgentJob) {
        status = String(localized: "Cancelling…")
        Task {
            await state.cancelAgentJob(job.id, reason: String(localized: "Cancelled by you."))
            status = nil
        }
    }
}

/// One assignment: what it is, where it is being done and where it stands.
struct AgentAssignmentRow: View {
    let job: AgentJob
    let presentation: AgentJob.Presentation
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(presentation.phase.needsUser ? ClaudeTheme.statusWarning : ClaudeTheme.textSecondary)
                    .frame(width: 22)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.displayTitle)
                        .font(.system(size: ClaudeTheme.size(13), weight: presentation.phase.needsUser ? .semibold : .regular))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)
                    if let line = detail {
                        Text(line)
                            .font(.system(size: ClaudeTheme.size(12)))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(2)
                    }
                    Text(origin)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                badge
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agent-assignment-\(job.displayTitle)")
    }

    private var icon: String { job.status.isActive ? presentation.phase.systemImage : job.kind.systemImage }

    private var detail: String? {
        if job.status.isActive { return presentation.statusLine(title: job.displayTitle) }
        return job.errorMessage?.isEmpty == false ? job.errorMessage : nil
    }

    /// "Nova · RxCode · 5 minutes ago"
    private var origin: String {
        [presentation.ownerName, presentation.projectName ?? String(localized: "New helper"),
         (job.finishedAt ?? job.createdAt).formatted(.relative(presentation: .named))]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private var badge: some View {
        if job.status.isActive {
            Text(presentation.phase.displayName)
                .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                .foregroundStyle(presentation.phase.needsUser ? ClaudeTheme.statusWarning
                    : presentation.phase == .working ? ClaudeTheme.statusRunning : ClaudeTheme.textSecondary)
        } else {
            AgentJobStatusBadge(status: job.status)
        }
    }
}
