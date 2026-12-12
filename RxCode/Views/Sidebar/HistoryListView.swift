import AppKit
import RxCodeCore
import SwiftUI

struct HistoryListView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.openWindow) private var openWindow
    var onOpenInInspector: (() -> Void)? = nil
    var scopedProjectId: UUID? = nil
    /// Selecting a row opens the thread in the Agents conversation pane.
    var opensInAgents = false
    /// Called after a row opens its thread, e.g. so a presenting sheet can dismiss.
    var onSelectSession: (() -> Void)? = nil

    private var isScoped: Bool { scopedProjectId != nil || (windowState.isProjectWindow && !opensInAgents) }
    private var includesAllProjects: Bool { !isScoped && showAllProjects }

    @State private var renamingSession: ChatSession?
    @State private var renameText = ""
    @AppStorage("historyShowAllProjects") private var showAllProjects = true
    @AppStorage("historyShowArchived") private var showArchived = false
    @State private var showDeleteAllAlert = false
    @State private var sessionToDelete: ChatSession?
    @State private var sessionToArchive: ChatSession?
    @State private var taskToEdit: ProjectTask?
    @State private var creatingTaskSessionIds: Set<String> = []
    @State private var showTaskCreationError = false
    @State private var collapsedPlanIDs: Set<String> = []

    var body: some View {
        let visibleSessions = sessions
        VStack(alignment: .leading, spacing: 0) {
            headerRow
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            if visibleSessions.isEmpty {
                emptyState
            } else {
                sessionList(visibleSessions)
            }
        }
        .alert(showArchived ? "Delete All Archived" : "Delete All", isPresented: $showDeleteAllAlert) {
            Button("Delete", role: .destructive) {
                let projectId: UUID?
                if isScoped {
                    projectId = scopedProjectId ?? windowState.selectedProject?.id
                } else {
                    projectId = showAllProjects ? nil : windowState.selectedProject?.id
                }
                let archivedOnly = showArchived
                Task { await appState.deleteAllSessions(projectId: projectId, archivedOnly: archivedOnly, in: windowState) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let isCurrentOnly = !includesAllProjects
            switch (showArchived, isCurrentOnly) {
            case (true, true):
                Text("All archived chats in the current project will be deleted. This action cannot be undone.")
            case (true, false):
                Text("All archived chats will be deleted. This action cannot be undone.")
            case (false, true):
                Text("All sessions in the current project will be deleted. This action cannot be undone.")
            case (false, false):
                Text("All sessions will be deleted. This action cannot be undone.")
            }
        }
        .alert("Delete Session", isPresented: isDeletingSessionBinding) {
            Button("Delete", role: .destructive) {
                if let session = sessionToDelete {
                    Task { await appState.deleteSession(session, in: windowState) }
                }
                sessionToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                sessionToDelete = nil
            }
        } message: {
            if sessionToDelete?.benchmarkID != nil {
                Text("All agent histories in this benchmark will be deleted. This action cannot be undone.")
            } else if let session = sessionToDelete {
                Text("\"\(session.title)\" will be deleted. This action cannot be undone.")
            } else {
                Text("This session will be deleted. This action cannot be undone.")
            }
        }
        .alert("Archive Chat", isPresented: isArchivingSessionBinding) {
            Button("Archive", role: .destructive) {
                if let session = sessionToArchive {
                    Task { await appState.archiveSession(session, in: windowState) }
                }
                sessionToArchive = nil
            }
            Button("Cancel", role: .cancel) {
                sessionToArchive = nil
            }
        } message: {
            if let session = sessionToArchive {
                Text("\"\(session.title)\" will be archived. Archived chats are hidden from the active list and can be restored from Archived.")
            } else {
                Text("This chat will be archived. Archived chats are hidden from the active list and can be restored from Archived.")
            }
        }
        .alert("Rename Session", isPresented: isRenamingBinding) {
            TextField("Session name", text: $renameText)
            Button("Rename") {
                if let session = renamingSession, !renameText.isEmpty {
                    Task { await appState.renameSession(session, to: renameText) }
                }
                renamingSession = nil
            }
            Button("Cancel", role: .cancel) {
                renamingSession = nil
            }
        }
        .sheet(item: $taskToEdit) { task in
            TaskFormSheet(payload: .task(task), defaultProjectId: task.projectId)
                .environment(appState)
                .environment(windowState)
        }
        .alert("Could Not Create Task", isPresented: $showTaskCreationError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("The chat has no readable messages, or the AI could not generate a task description. Try again later.")
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack {
            Text(showArchived ? "Archived" : "History")
                .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .textCase(.uppercase)

            Spacer()

            // No need to toggle all/current in the project window
            if !isScoped {
                Button {
                    showAllProjects.toggle()
                } label: {
                    Image(systemName: showAllProjects ? "tray.2" : "tray")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(showAllProjects ? ClaudeTheme.accent : ClaudeTheme.textTertiary)
                }
                .buttonStyle(.borderless)
                .help(showAllProjects ? "Show current project only" : "Show all projects")
            }

            Button {
                showArchived.toggle()
            } label: {
                Image(systemName: showArchived ? "archivebox.fill" : "archivebox")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(showArchived ? ClaudeTheme.accent : ClaudeTheme.textTertiary)
            }
            .buttonStyle(.borderless)
            .help(showArchived ? "Show active chats" : "Show archived chats")
            .accessibilityIdentifier("history-archive-filter")

            Button {
                showDeleteAllAlert = true
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
            .buttonStyle(.borderless)
            .help(showArchived ? "Delete All Archived" : "Delete All")
        }
    }

    // MARK: - Session List

    private func sessionList(_ visibleSessions: [DisplaySession]) -> some View {
        let calendar = Calendar.current
        let selectedSessionID = selectedSessionBinding.wrappedValue
        let groups = Self.planGroups(in: visibleSessions)
        let pinned = groups.filter(\.isPinned)
        let days = Dictionary(grouping: groups.filter { !$0.isPinned }) {
            calendar.startOfDay(for: $0.updatedAt)
        }
        return List(selection: selectedSessionBinding) {
            if !pinned.isEmpty {
                Section {
                    ForEach(pinned) { group in groupRows(group, selection: selectedSessionID) }
                } header: {
                    Text("Pinned").foregroundStyle(ClaudeTheme.textSecondary)
                }
            }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Section {
                    ForEach(days[day] ?? []) { group in groupRows(group, selection: selectedSessionID) }
                } header: {
                    Group {
                        if calendar.isDateInToday(day) {
                            Text("Today")
                        } else if calendar.isDateInYesterday(day) {
                            Text("Yesterday")
                        } else {
                            Text(day, format: .dateTime.year().month(.wide).day())
                        }
                    }
                    .foregroundStyle(ClaudeTheme.textSecondary)
                }
            }
        }
        .listStyle(.sidebar)
        .animation(.default, value: visibleSessions)
        .onChange(of: selectedSessionID) { _, id in
            if let parent = visibleSessions.first(where: { $0.id == id })?.summary.implementationParentID {
                collapsedPlanIDs.remove(parent)
            }
        }
    }

    @ViewBuilder
    private func groupRows(_ group: PlanGroup, selection: String?) -> some View {
        HStack(spacing: 4) {
            if !group.runs.isEmpty {
                Button {
                    if !collapsedPlanIDs.insert(group.id).inserted { collapsedPlanIDs.remove(group.id) }
                } label: {
                    Image(systemName: collapsedPlanIDs.contains(group.id) ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .frame(width: 16, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(collapsedPlanIDs.contains(group.id) ? "Show implementations" : "Hide implementations")
                .accessibilityIdentifier("history-plan-disclosure-\(group.id)")
            }
            sessionRow(group.root)
        }
        .themedListRow(group.id, selection: selection)
        if !collapsedPlanIDs.contains(group.id) {
            ForEach(group.runs) { run in
                sessionRow(run)
                    .padding(.leading, 20)
                    .themedListRow(run.id, selection: selection)
            }
        }
    }

    private var selectedSessionBinding: Binding<String?> {
        Binding<String?>(
            get: { appState.historyRowID(for: appState.currentSession(in: windowState)?.id) },
            set: { id in
                // A native List can select on mouse down, before it knows whether
                // the user is starting a drag. The row handles completed clicks.
                guard NSApp.currentEvent?.type == .keyDown else { return }
                // List can write its selection while leaving the conversation pane.
                guard !opensInAgents || windowState.generalRoute == .agents && windowState.showsWorkspaceConversation else { return }
                if let id {
                    appState.selectSession(id: id, inAgents: opensInAgents, in: windowState)
                    onSelectSession?()
                }
            }
        )
    }

    private func sessionRow(_ session: DisplaySession) -> some View {
        let projectName = includesAllProjects ? session.projectName : nil
        let subtitle = session.summary.implementationParentID == nil && session.summary.benchmarkID == nil ? projectName : appState.linkedThreadLabel(for: session.summary)
        return HStack(spacing: 8) {
            SessionSidebarRow(
                title: session.title,
                projectName: subtitle,
                updatedAt: session.updatedAt,
                isPinned: session.isPinned,
                isBackgroundStreaming: session.isBackgroundStreaming
            )
            if appState.isThreadInterrupted(session.summary) {
                InterruptedThreadLabel()
            }
            AttentionBadge(attention: appState.threadAttention(sessionKey: session.id, in: windowState))
        }
        .task(id: session.id) { await appState.loadLegacyTurnOutcome(for: session.summary) }
        .accessibilityIdentifier("history-thread-\(session.id)")
        .contentShape(Rectangle())
        .onTapGesture {
            appState.selectSession(id: session.id, inAgents: opensInAgents, in: windowState)
            onSelectSession?()
        }
        .accessibilityAction {
            appState.selectSession(id: session.id, inAgents: opensInAgents, in: windowState)
            onSelectSession?()
        }
        .threadContextMenu(for: session.id, onOpenInInspector: onOpenInInspector) {
            let summary = session.summary
            let linkedTask = appState.linkedTask(forSessionId: summary.id, projectId: summary.projectId)

            Button {
                openWindow(
                    id: "chat-window",
                    value: ChatWindowValue(
                        instanceId: UUID(),
                        workspaceID: appState.activeWorkspace.id,
                        sessionId: session.id
                    )
                )
            } label: {
                Label("Open in New Window", systemImage: "macwindow")
            }

            if let linkedTask {
                Button {
                    taskToEdit = linkedTask
                } label: {
                    Label("Jump to Task", systemImage: "link")
                }
            } else if summary.projectId != Project.globalChatID {
                Button {
                    createTask(from: summary)
                } label: {
                    Label("Create Task from Chat with AI", systemImage: "sparkles")
                }
                .disabled(creatingTaskSessionIds.contains(summary.id))
            }

            if opensInAgents {
                ChatCreationActions(sessionID: summary.id) { windowState.chatCreationIntent = $0 }
            }

            Divider()

            Button {
                renameText = session.title
                renamingSession = summary.makeSession()
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            Button {
                Task { await appState.togglePinSession(summary.makeSession()) }
            } label: {
                if session.isPinned {
                    Label("Unpin", systemImage: "pin.slash")
                } else {
                    Label("Pin", systemImage: "pin")
                }
            }

            Button {
                if summary.isArchived {
                    Task {
                        await appState.unarchiveSession(summary.makeSession(), in: windowState)
                    }
                } else {
                    sessionToArchive = summary.makeSession()
                }
            } label: {
                if summary.isArchived {
                    Label("Unarchive", systemImage: "tray.and.arrow.up")
                } else {
                    Label("Archive", systemImage: "archivebox")
                }
            }

            let hookItems = appState.threadContextMenuItems(for: summary)
            if !hookItems.isEmpty {
                Divider()
                HookContextMenuItems(items: hookItems)
            }

            Divider()

            Button(role: .destructive) {
                sessionToDelete = summary.makeSession()
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func createTask(from summary: ChatSession.Summary) {
        guard creatingTaskSessionIds.insert(summary.id).inserted else { return }
        Task {
            let created = await appState.createTaskFromChat(summary)
            creatingTaskSessionIds.remove(summary.id)
            if let created {
                taskToEdit = created
            } else if let existing = appState.linkedTask(forSessionId: summary.id, projectId: summary.projectId) {
                taskToEdit = existing
            } else {
                showTaskCreationError = true
            }
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: showArchived ? "archivebox" : "bubble.left.and.bubble.right")
                .font(.system(size: ClaudeTheme.size(20)))
                .foregroundStyle(ClaudeTheme.textTertiary)
            Text(showArchived ? "No archived chats" : "No chat history")
                .font(.system(size: ClaudeTheme.size(13)))
                .foregroundStyle(ClaudeTheme.textSecondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Display Model

    struct DisplaySession: Identifiable, Equatable {
        let summary: ChatSession.Summary
        var id: String { summary.id }
        var title: String { summary.title }
        var updatedAt: Date { summary.updatedAt }
        var isPinned: Bool { summary.isPinned }
        let isBackgroundStreaming: Bool
        let projectName: String?
    }

    struct PlanGroup: Identifiable {
        let root: DisplaySession
        let runs: [DisplaySession]
        var id: String { root.id }
        let isPinned: Bool
        let updatedAt: Date

        init(root: DisplaySession, runs: [DisplaySession]) {
            self.root = root
            self.runs = runs
            isPinned = root.isPinned || runs.contains(where: \.isPinned)
            updatedAt = runs.reduce(root.updatedAt) { max($0, $1.updatedAt) }
        }
    }

    static func planGroups(in sessions: [DisplaySession]) -> [PlanGroup] {
        let ids = Set(sessions.map(\.id))
        var roots: [DisplaySession] = []
        var byParent: [String: [DisplaySession]] = [:]
        for session in sessions {
            if let parent = session.summary.implementationParentID, ids.contains(parent), parent != session.id {
                byParent[parent, default: []].append(session)
            } else {
                roots.append(session)
            }
        }
        return roots
            .map { PlanGroup(root: $0, runs: byParent[$0.id] ?? []) }
            .sorted {
                if $0.isPinned != $1.isPinned { return $0.isPinned }
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id < $1.id
            }
    }

    private var sessions: [DisplaySession] {
        if !includesAllProjects {
            return currentProjectSessions
        } else {
            return allProjectSessions
        }
    }

    static func sessionOrder(
        _ a: ChatSession.Summary, _ b: ChatSession.Summary
    ) -> Bool {
        if a.isPinned != b.isPinned { return a.isPinned }
        return a.updatedAt > b.updatedAt
    }

    /// Filter + sort the summary feed for the History sidebar.
    ///
    /// `projectId == nil` returns the all-projects feed (deduplicated by id).
    /// `projectId != nil` returns sessions scoped to that project. In either
    /// mode the result includes ONLY summaries whose `isArchived` matches
    /// `showArchived`, so archived chats never leak into the active list and
    /// active chats never leak into the Archived view.
    static func filteredSummaries(
        from summaries: [ChatSession.Summary],
        projectId: UUID?,
        showArchived: Bool
    ) -> [ChatSession.Summary] {
        // Side chats belong to their main thread's inspector, not the thread list.
        let summaries = summaries.filter { !$0.isSideChat }
        if let projectId {
            return summaries
                .filter { $0.projectId == projectId && $0.isArchived == showArchived }
                .groupingBenchmarks()
                .sorted { sessionOrder($0, $1) }
        }
        var seen = Set<String>()
        return summaries
            .filter { $0.isArchived == showArchived }
            .groupingBenchmarks()
            .sorted { sessionOrder($0, $1) }
            .filter { seen.insert($0.id).inserted }
    }

    private var currentProjectSessions: [DisplaySession] {
        guard let projectId = scopedProjectId ?? windowState.selectedProject?.id else { return [] }
        let streamingIds = appState.backgroundStreamingSessionIds(in: windowState)
        return Self.filteredSummaries(
            from: appState.allSessionSummaries,
            projectId: projectId,
            showArchived: showArchived
        ).map { summary in
            DisplaySession(
                summary: summary,
                isBackgroundStreaming: summary.benchmarkID == nil ? streamingIds.contains(summary.id) : appState.historyStatus(for: summary, in: windowState) == .streaming,
                projectName: nil
            )
        }
    }

    private var allProjectSessions: [DisplaySession] {
        let projectNames = Dictionary(
            uniqueKeysWithValues: appState.sessionProjects.map { ($0.id, $0.name) }
        )
        let streamingIds = appState.backgroundStreamingSessionIds(in: windowState)
        return Self.filteredSummaries(
            from: appState.allSessionSummaries,
            projectId: nil,
            showArchived: showArchived
        ).map { summary in
            DisplaySession(
                summary: summary,
                isBackgroundStreaming: summary.benchmarkID == nil ? streamingIds.contains(summary.id) : appState.historyStatus(for: summary, in: windowState) == .streaming,
                projectName: projectNames[summary.projectId] ?? appState.sessionProject(id: summary.projectId)?.name
            )
        }
    }

    // MARK: - Helpers

    private var isDeletingSessionBinding: Binding<Bool> {
        Binding(
            get: { sessionToDelete != nil },
            set: { if !$0 { sessionToDelete = nil } }
        )
    }

    private var isArchivingSessionBinding: Binding<Bool> {
        Binding(
            get: { sessionToArchive != nil },
            set: { if !$0 { sessionToArchive = nil } }
        )
    }

    private var isRenamingBinding: Binding<Bool> {
        Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        )
    }

}

#Preview {
    HistoryListView()
        .environment(AppState())
        .environment(WindowState())
        .frame(width: 260)
}
