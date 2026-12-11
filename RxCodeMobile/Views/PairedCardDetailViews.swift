import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

// MARK: - Paired Mac Workspace Details

struct PairedCardProjectDetailView: View {
    let projectID: String
    let fallbackTitle: String?
    let originatingDesktopKey: String?

    @EnvironmentObject private var state: MobileAppState

    private var workspaceMatches: Bool {
        guard state.isPaired else { return false }
        guard let originatingDesktopKey, !originatingDesktopKey.isEmpty else { return true }
        return state.pairedDesktopPubkey == originatingDesktopKey
    }

    private var resolvedProject: Project? {
        guard workspaceMatches else { return nil }
        let lookup = ScopedProjectLookup(
            scope: .macWorkspace,
            scopeID: state.pairedDesktopPubkey,
            candidates: ProjectMentionCandidate.from(projects: state.projects, scopeID: state.pairedDesktopPubkey)
        )
        guard let candidate = lookup.project(
            id: projectID,
            expectedScope: .macWorkspace,
            expectedScopeID: originatingDesktopKey
        ), let uuid = UUID(uuidString: candidate.id) else {
            return nil
        }
        return state.projects.first { $0.id == uuid }
    }

    var body: some View {
        Group {
            if !workspaceMatches {
                ContentUnavailableView(
                    "Project Unavailable",
                    systemImage: "laptopcomputer.trianglebadge.exclamationmark",
                    description: Text("This project belongs to another paired Mac workspace or your Mac is currently disconnected.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("card-detail-unavailable")
            } else if let project = resolvedProject {
                projectContent(project)
            } else {
                ContentUnavailableView(
                    "Project Unavailable",
                    systemImage: "folder.badge.questionmark",
                    description: Text("This project could not be found on your paired Mac. It may have been removed from the workspace.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("card-detail-unavailable")
            }
        }
        .navigationTitle(resolvedProject?.name ?? fallbackTitle ?? "Project")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func projectContent(_ project: Project) -> some View {
        let board = state.taskBoardsByProject[project.id]?.board
        let tasks = board?.tasks ?? []
        let completed = tasks.filter { $0.status == .done }.count
        let total = tasks.count
        let threads = state.sessionListIndex.projects[project.id]?.sessions ?? []
        let branch = state.projectBranches[project.id]

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(project.name)
                        .font(.title2.bold())
                    Text(project.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let branch, !branch.isEmpty {
                        Label(branch, systemImage: "arrow.triangle.branch")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                if total > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Task Progress")
                                .font(.headline)
                            Spacer()
                            Text("\(completed) of \(total)")
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: Double(completed), total: Double(total))
                            .tint(completed == total ? ClaudeTheme.statusSuccess : ClaudeTheme.accent)
                    }
                    .padding()
                    .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Threads")
                            .font(.headline)
                        Spacer()
                        if !threads.isEmpty {
                            Text("\(threads.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }

                    if threads.isEmpty {
                        Text("No threads in this project yet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(threads.prefix(12)) { session in
                            NavigationLink {
                                PairedCardThreadDetailView(
                                    threadID: session.id,
                                    projectID: project.id.uuidString,
                                    fallbackTitle: session.title,
                                    originatingDesktopKey: originatingDesktopKey
                                )
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(session.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(PairedCardThreadDetailView.statusLabel(for: session))
                                            .font(.caption)
                                            .foregroundStyle(session.isStreaming ? ClaudeTheme.statusRunning : .secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if session.id != threads.prefix(12).last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .padding()
                .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding()
        }
        .background(ClaudeTheme.background)
        .accessibilityIdentifier("paired-card-project-detail")
    }
}

struct PairedCardThreadDetailView: View {
    let threadID: String
    let projectID: String?
    let fallbackTitle: String?
    let originatingDesktopKey: String?

    @EnvironmentObject private var state: MobileAppState

    private var workspaceMatches: Bool {
        guard state.isPaired else { return false }
        guard let originatingDesktopKey, !originatingDesktopKey.isEmpty else { return true }
        return state.pairedDesktopPubkey == originatingDesktopKey
    }

    private var resolvedSessionID: String {
        state.resolveSessionID(threadID)
    }

    private var resolvedSession: SessionSummary? {
        guard workspaceMatches else { return nil }
        guard let summary = state.sessionSummary(sessionID: resolvedSessionID) else { return nil }
        if let projectID, let expectedUUID = UUID(uuidString: projectID), summary.projectId != expectedUUID {
            return nil
        }
        return summary
    }

    private var messages: [ChatMessage] {
        state.messagesBySession[resolvedSessionID] ?? []
    }

    var body: some View {
        Group {
            if !workspaceMatches {
                ContentUnavailableView(
                    "Thread Unavailable",
                    systemImage: "laptopcomputer.trianglebadge.exclamationmark",
                    description: Text("This thread belongs to another paired Mac workspace or your Mac is currently disconnected.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("card-detail-unavailable")
            } else if let session = resolvedSession {
                threadContent(session)
            } else {
                ContentUnavailableView(
                    "Thread Unavailable",
                    systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    description: Text("This thread is no longer available on your paired Mac. It may have been deleted.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("card-detail-unavailable")
            }
        }
        .navigationTitle(resolvedSession?.title ?? fallbackTitle ?? "Thread")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: resolvedSessionID) {
            guard resolvedSession != nil, messages.isEmpty else { return }
            await state.requestThreadMessages(sessionID: resolvedSessionID)
        }
    }

    @ViewBuilder
    private func threadContent(_ session: SessionSummary) -> some View {
        let summary = state.threadSummary(sessionID: session.id)
        let project = state.projects.first { $0.id == session.projectId }

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(session.title)
                            .font(.title3.bold())
                        Spacer(minLength: 8)
                        Text(Self.statusLabel(for: session))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .foregroundStyle(session.isStreaming ? ClaudeTheme.statusRunning : ClaudeTheme.textSecondary)
                            .background(
                                (session.isStreaming ? ClaudeTheme.statusRunning : ClaudeTheme.textSecondary).opacity(0.14),
                                in: Capsule()
                            )
                    }
                    if let project {
                        Label(project.name, systemImage: "folder")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let progress = session.progress, progress.total > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Thread tasks")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(progress.done) of \(progress.total)")
                                    .font(.caption.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: Double(progress.done), total: Double(progress.total))
                        }
                        .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                if let summary, !summary.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Summary")
                            .font(.headline)
                        MarkdownContentView(text: summary.summary)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Recent Messages")
                        .font(.headline)
                    if messages.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading messages from Mac…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(messages.suffix(12)) { message in
                            let body = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !body.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(message.role == .user ? "You" : "Assistant")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    MarkdownContentView(text: body)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(
                                    message.role == .user ? ClaudeTheme.surfaceSecondary : ClaudeTheme.background,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding()
        }
        .background(ClaudeTheme.background)
        .accessibilityIdentifier("paired-card-thread-detail")
    }

    static func statusLabel(for session: SessionSummary) -> String {
        if session.isStreaming { return "Active" }
        if session.attention != .none { return "Needs attention" }
        if session.isInterrupted { return "Interrupted" }
        if session.isArchived { return "Archived" }
        return "Idle"
    }
}
