import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Sheet destination opened from a `JSONUIToolCard` (`view_project` / `view_thread`)
/// and owned by the hosting conversation screen (`FlowcyAgentView` or `MobileChatView`).
enum MobileCardDetailTarget: Identifiable, Hashable {
    case project(id: String, title: String?, scope: ProjectMentionScope, scopeID: String?)
    case thread(id: String, projectID: String?, title: String?, scope: ProjectMentionScope, scopeID: String?)

    init(action: JSONUIHostAction, scope: ProjectMentionScope, scopeID: String?) {
        switch action {
        case let .viewProject(projectID, title):
            self = .project(id: projectID, title: title, scope: scope, scopeID: scopeID)
        case let .viewThread(threadID, projectID, title):
            self = .thread(id: threadID, projectID: projectID, title: title, scope: scope, scopeID: scopeID)
        }
    }

    var id: String {
        switch self {
        case let .project(id, _, scope, scopeID):
            "project:\(scope.rawValue):\(scopeID ?? ""):\(id)"
        case let .thread(id, projectID, _, scope, scopeID):
            "thread:\(scope.rawValue):\(scopeID ?? ""):\(projectID ?? ""):\(id)"
        }
    }
}

/// Native detail sheet for project progress and thread detail card actions.
/// Resolves each referenced ID strictly within its originating account or paired workspace.
struct MobileCardDetailSheet: View {
    let target: MobileCardDetailTarget
    let currentAccountID: String?
    let onDismiss: () -> Void

    @EnvironmentObject private var state: MobileAppState
    @Environment(MobileCloudState.self) private var cloud

    var body: some View {
        NavigationStack {
            Group {
                switch target {
                case let .project(id, title, .flowcyAccount, scopeID):
                    FlowcyCardProjectDetailView(
                        projectID: id,
                        fallbackTitle: title,
                        originatingAccountID: scopeID,
                        currentAccountID: currentAccountID
                    )
                case let .thread(id, projectID, title, .flowcyAccount, scopeID):
                    FlowcyCardThreadDetailView(
                        threadID: id,
                        projectID: projectID,
                        fallbackTitle: title,
                        originatingAccountID: scopeID,
                        currentAccountID: currentAccountID
                    )
                case let .project(id, title, .macWorkspace, scopeID):
                    PairedCardProjectDetailView(
                        projectID: id,
                        fallbackTitle: title,
                        originatingDesktopKey: scopeID
                    )
                case let .thread(id, projectID, title, .macWorkspace, scopeID):
                    PairedCardThreadDetailView(
                        threadID: id,
                        projectID: projectID,
                        fallbackTitle: title,
                        originatingDesktopKey: scopeID
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        MobileHaptics.buttonTap()
                        onDismiss()
                    }
                    .accessibilityIdentifier("card-detail-done")
                }
            }
        }
        .mobileSheetPresentation([.large])
    }
}

// MARK: - Flowcy Account Details

private struct FlowcyCardProjectDetailView: View {
    let projectID: String
    let fallbackTitle: String?
    let originatingAccountID: String?
    let currentAccountID: String?

    @Environment(MobileCloudState.self) private var cloud
    @State private var isLoading = true
    @State private var loadError: String?

    private var accountMatches: Bool {
        guard let originatingAccountID, !originatingAccountID.isEmpty else { return currentAccountID != nil }
        return currentAccountID == originatingAccountID
    }

    private var resolvedProject: CloudProject? {
        guard accountMatches else { return nil }
        let lookup = ScopedProjectLookup(
            scope: .flowcyAccount,
            scopeID: currentAccountID,
            candidates: ProjectMentionCandidate.from(cloudProjects: cloud.projects, scopeID: currentAccountID)
        )
        guard let candidate = lookup.project(id: projectID, expectedScope: .flowcyAccount, expectedScopeID: originatingAccountID) else {
            return nil
        }
        return cloud.projects.first { $0.id == candidate.id }
    }

    var body: some View {
        Group {
            if !accountMatches {
                unavailableView(
                    title: "Project Unavailable",
                    message: "This project belongs to a different Flowcy account. Switch back to the originating account to view it."
                )
            } else if let project = resolvedProject {
                projectContent(project)
            } else if isLoading {
                ProgressView("Loading project…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                unavailableView(
                    title: "Project Unavailable",
                    message: loadError ?? "This project could not be found in your signed-in Flowcy account. It may have been deleted or you may no longer have access."
                )
            }
        }
        .navigationTitle(resolvedProject?.title ?? fallbackTitle ?? "Project")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: projectID) {
            guard accountMatches else { isLoading = false; return }
            isLoading = true
            loadError = nil
            if resolvedProject == nil {
                await cloud.refresh()
            }
            if let project = resolvedProject {
                try? await cloud.loadBoard(project.id)
            }
            isLoading = false
        }
    }

    @ViewBuilder
    private func projectContent(_ project: CloudProject) -> some View {
        let board = cloud.boards[project.id]
        let tasks = board?.tasks ?? []
        let completed = tasks.filter { $0.fields.status.lowercased() == "done" }.count
        let total = tasks.count

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(project.title)
                        .font(.title2.bold())
                    if let repo = project.repositoryFullName, !repo.isEmpty {
                        Label(repo, systemImage: "chevron.left.forwardslash.chevron.right")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let description = project.description, !description.isEmpty {
                        MarkdownContentView(text: description)
                            .font(.body)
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

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Tasks")
                            .font(.headline)
                        ForEach(tasks.prefix(15)) { task in
                            let isDone = task.fields.status.lowercased() == "done"
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isDone ? ClaudeTheme.statusSuccess : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(task.fields.title)
                                        .font(.subheadline.weight(.medium))
                                    Text(task.fields.status)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            if task.id != tasks.prefix(15).last?.id {
                                Divider()
                            }
                        }
                    }
                    .padding()
                    .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else if isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking task records…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                }
            }
            .padding()
        }
        .background(ClaudeTheme.background)
        .accessibilityIdentifier("flowcy-card-project-detail")
    }

    private func unavailableView(title: String, message: String) -> some View {
        ContentUnavailableView(title, systemImage: "folder.badge.questionmark", description: Text(message))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("card-detail-unavailable")
    }
}

private struct FlowcyCardThreadDetailView: View {
    let threadID: String
    let projectID: String?
    let fallbackTitle: String?
    let originatingAccountID: String?
    let currentAccountID: String?

    @State private var sessionTitle: String?
    @State private var statusText: String?
    @State private var messages: [JSONValue] = []
    @State private var isLoading = true
    @State private var unavailableReason: String?

    private var accountMatches: Bool {
        guard let originatingAccountID, !originatingAccountID.isEmpty else { return currentAccountID != nil }
        return currentAccountID == originatingAccountID
    }

    private struct Row: Identifiable {
        let id: Int
        let role: String
        let text: String
        let tools: [ToolCall]
    }

    private var rows: [Row] {
        let groups = SavedSessionToolCalls.groups(in: messages)
        return messages.enumerated().compactMap { index, message in
            let text = Self.extractText(message).trimmingCharacters(in: .whitespacesAndNewlines)
            let tools = groups[index]
            guard !text.isEmpty || !tools.isEmpty else { return nil }
            let role = message["role"]?.stringValue ?? "assistant"
            return Row(id: index, role: role, text: text, tools: tools)
        }
    }

    var body: some View {
        Group {
            if !accountMatches {
                ContentUnavailableView(
                    "Thread Unavailable",
                    systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    description: Text("This thread belongs to a different Flowcy account. Switch back to the originating account to view it.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("card-detail-unavailable")
            } else if isLoading {
                ProgressView("Loading thread…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let unavailableReason {
                ContentUnavailableView(
                    "Thread Unavailable",
                    systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    description: Text(unavailableReason)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("card-detail-unavailable")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let statusText, !statusText.isEmpty {
                            HStack {
                                Label(statusText.capitalized, systemImage: "circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ClaudeTheme.accent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(ClaudeTheme.accent.opacity(0.14), in: Capsule())
                                Spacer()
                            }
                        }

                        if rows.isEmpty {
                            ContentUnavailableView(
                                "No Messages",
                                systemImage: "bubble.left.and.bubble.right",
                                description: Text("This thread does not have any saved messages yet.")
                            )
                            .frame(maxWidth: .infinity, minHeight: 240)
                        } else {
                            ForEach(rows) { row in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(row.role == "user" ? "You" : "Assistant")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    if !row.text.isEmpty {
                                        MarkdownContentView(text: row.text)
                                            .textSelection(.enabled)
                                    }
                                    if !row.tools.isEmpty {
                                        ToolActivityGroupView(tools: row.tools)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                                .background(
                                    row.role == "user" ? ClaudeTheme.surfaceSecondary : ClaudeTheme.surfacePrimary,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                )
                            }
                        }
                    }
                    .padding()
                }
                .background(ClaudeTheme.background)
                .accessibilityIdentifier("flowcy-card-thread-detail")
            }
        }
        .navigationTitle(sessionTitle ?? fallbackTitle ?? "Thread")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: threadID) {
            await load()
        }
    }

    private func load() async {
        guard accountMatches else { isLoading = false; return }
        isLoading = true
        unavailableReason = nil
        do {
            let encodedID = threadID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? threadID
            let payload = try await FlowcyAPI().read("sessions/\(encodedID)")
            let root = payload["session"] ?? payload
            if let expectedProject = projectID,
               let actualProject = root["projectId"]?.stringValue ?? root["project_id"]?.stringValue,
               !actualProject.isEmpty, actualProject != expectedProject {
                unavailableReason = "This thread is no longer linked to the referenced project."
                isLoading = false
                return
            }
            sessionTitle = root["title"]?.stringValue ?? root["name"]?.stringValue
            statusText = root["status"]?.stringValue
            messages = root["messages"]?.arrayValue ?? payload["messages"]?.arrayValue ?? []
        } catch FlowcyError.denied {
            unavailableReason = "You no longer have access to this thread in your Flowcy account."
        } catch FlowcyError.transport(404) {
            unavailableReason = "This thread could not be found. It may have been deleted."
        } catch {
            unavailableReason = "This thread is currently unavailable (\(error.localizedDescription))."
        }
        isLoading = false
    }

    private static func extractText(_ message: JSONValue) -> String {
        if let text = message["content"]?.stringValue { return text }
        if let text = message["text"]?.stringValue { return text }
        if let parts = message["content"]?.arrayValue {
            return parts.compactMap { part in
                part["type"]?.stringValue == "text" ? part["text"]?.stringValue : nil
            }.joined(separator: "\n\n")
        }
        return ""
    }
}

// MARK: - Paired Mac Workspace Details

private struct PairedCardProjectDetailView: View {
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

private struct PairedCardThreadDetailView: View {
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
