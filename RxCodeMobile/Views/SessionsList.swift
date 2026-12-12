import RxCodeCore
import RxCodeSync
import SwiftUI
import os

enum MobileDraftSessionID {
    private static let prefix = "draft-new"

    static func make(projectID: UUID) -> String {
        "\(prefix):\(projectID.uuidString):\(UUID().uuidString)"
    }

    static func projectID(from id: String) -> UUID? {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == prefix else { return nil }
        return UUID(uuidString: String(parts[1]))
    }

    static func isDraft(_ id: String) -> Bool {
        projectID(from: id) != nil
    }
}

struct SessionsList: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let projectID: UUID
    @Binding var selected: String?
    var usesSelection = true
    /// Opens a thread when `usesSelection` is false (stack-based iPhone navigation).
    var onOpenThread: ((String) -> Void)?
    @State private var searchText = ""
    @State private var showGroups = false
    @State private var createGroup = false
    @State private var showingNewThread = false
    @State private var createdSessionID: String?
    @State private var showingTasks = false
    @State private var showingDeleteProjectConfirm = false
    @State private var showingSearch = false
    @State private var isCreatingPR = false
    @State private var isCreatingReview = false
    @State private var isCommittingProject = false

    // Autopilot actions (1:1 with the desktop project menu), moved here from the
    // project list card so they live in the project detail toolbar.
    @State private var autopilotStatus: AutopilotProjectStatus?
    @State private var showingSecretsDownload = false
    @State private var showingReleaseCreate = false
    @State private var autopilotSetupChat: AutopilotSetupChat?
    @State private var autopilotInfo: AutopilotMenuInfo?

    // Serializable menus fetched from the desktop (the same hook-built items the
    // Mac renders). `.contextMenu` builds synchronously, so they're prefetched
    // into these caches when the project / each thread appears.
    @State private var projectMenuItems: [MenuItem] = []
    @State private var threadMenus: [String: [MenuItem]] = [:]
    @State private var threadMenuKeys: [String: String] = [:]
    @State private var threadMenuGeneration = 0
    @State private var isRunningMenuCommand = false

    private var project: Project? {
        state.projects.first { $0.id == projectID }
    }

    /// Current branch resolved on the desktop for this project.
    private var currentBranch: String? {
        state.projectBranches[projectID]
    }

    /// CI/PR status for the project's current branch, used to gate "Create PR".
    private var ciStatus: ProjectCIStatus? {
        state.ciStatusByProject[projectID]
    }

    /// Number of rows currently materialized. The list grows in `pageSize`
    /// increments as the user scrolls so we never render every thread at once.
    @State private var displayLimit = SessionsList.pageSize
    private static let pageSize = 20
    private static let performanceLogger = Logger(subsystem: "com.rxlab.RxCodeMobile", category: "ListPerformance")

    /// Parent thread ids whose nested review children are currently expanded.
    @State private var expandedReviewParentIds: Set<String> = []

    var body: some View {
        threadList
            .navigationTitle("Threads")
            .toolbar {
                toolbarContent
            }
            .toolbar(usesSelection ? .automatic : .hidden, for: .tabBar)
            .toolbar {
                // Show search button in bottom bar on iPhone when tab bar is hidden
                if !usesSelection {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Spacer()
                        Button {
                            showingSearch = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                    }
                }
            }
            .fullScreenCover(isPresented: $showingSearch) {
                FullScreenSearchView(isPresented: $showingSearch)
                    .environmentObject(state)
            }
            .sheet(isPresented: $showingNewThread, onDismiss: {
                guard let id = createdSessionID else { return }
                createdSessionID = nil
                let resolved = state.resolveSessionID(id)
                state.pendingDeepLink = MobileDeepLink(sessionID: resolved, projectID: projectID)
            }) {
                NewThreadSheet(projectID: projectID) { newSessionID in
                    createdSessionID = newSessionID
                }
                .environmentObject(state)
                .mobileSheetPresentation()
            }
            .sheet(isPresented: $showGroups) {
                MobileProjectGroups(projectID: projectID, creating: createGroup)
            }
            .sheet(isPresented: $showingTasks) {
                NavigationStack {
                    MobileTaskBoardView(projectID: projectID) { sessionID in
                        state.pendingDeepLink = MobileDeepLink(sessionID: sessionID, projectID: projectID)
                    }
                    .environmentObject(state)
                }
                // This sheet closes with its own Done button, not the workspace's.
                .environment(\.closeRemoteWorkspace, nil)
                .mobileSheetPresentation([.large])
            }
            .modifier(SessionsListSearchModifier(
                isEnabled: usesSelection, // Only show search on iPad (usesSelection=true)
                searchText: $searchText,
                displayLimit: $displayLimit,
                pageSize: Self.pageSize,
                state: state
            ))
            .overlay {
                if usesDesktopSearch, !state.isSearching, desktopSearchHits.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else if !usesDesktopSearch, filtered.isEmpty && !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else if filtered.isEmpty && searchText.isEmpty {
                    emptyStateView
                }
            }
            .projectAutopilotMenuHost(
                project: project,
                status: $autopilotStatus,
                showDownloadSheet: $showingSecretsDownload,
                showReleaseCreate: $showingReleaseCreate,
                setupChat: $autopilotSetupChat,
                info: $autopilotInfo,
                state: state
            )
            .confirmationDialog(
                "Delete Project?",
                isPresented: $showingDeleteProjectConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete Project", role: .destructive) {
                    Task {
                        await state.deleteProject(projectID: projectID)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes “\(project?.name ?? "this project")” and all its threads from RxCode. Your files on the Mac are not deleted.")
            }
            .mobileAutopilotLoadingDialog(
                isCreatingPR,
                title: "Creating Pull Request…",
                message: "The Mac is pushing the branch and opening the PR."
            )
            .mobileAutopilotLoadingDialog(
                isCreatingReview,
                title: "Starting Code Review…",
                message: "The Mac is starting a Code Review thread for this branch."
            )
            .mobileAutopilotLoadingDialog(
                isCommittingProject,
                title: "Committing Changes…",
                message: "The Mac is starting a commit thread for this project."
            )
            .mobileAutopilotLoadingDialog(
                isRunningMenuCommand,
                title: "Working…",
                message: "The Mac is performing the requested action."
            )
            .onChange(of: projectID) { _, _ in
                displayLimit = Self.pageSize
                expandedReviewParentIds = []
                threadMenus = [:]
                threadMenuKeys = [:]
            }
            .task(id: projectMenuRefreshKey) {
                // Prefetch the project's serializable context menu from the Mac,
                // re-keyed on the git-dirty + PR state it's gated by so it
                // refreshes after commits / PR creation / status polls.
                projectMenuItems = (try? await state.fetchProjectMenu(projectId: projectID)) ?? []
            }
    }

    /// Invalidation key for the project menu: changes when the desktop status the
    /// menu is conditionally built from changes, so the prefetch re-runs.
    private var projectMenuRefreshKey: String {
        let dirty = state.projectDirtyByProject[projectID].map(String.init) ?? "nil"
        let pr = ciStatus?.prNumber.map(String.init) ?? "nil"
        return "\(projectID.uuidString)|\(dirty)|\(pr)"
    }

    /// Invalidation key for a thread menu: changes when the thread's
    /// file-edit / review-thread gating changes.
    private func threadMenuRefreshKey(_ session: SessionSummary) -> String {
        "\(state.pairedDesktopPubkey)|\(state.relayURL)|\(session.id)|\(session.hasRecordedFileChanges)|\(session.isCodeReviewThread)|\(session.isStreaming)|\(projectMenuRefreshKey)|\(threadMenuGeneration)"
    }

    // MARK: - Serializable menu handling

    /// The handler installed on fetched `MenuItem`s. Commands run on the Mac via
    /// the shared dispatcher (`executeMenuCommand`); deep links open the matching
    /// on-device sheet / setup chat, reusing the existing autopilot UI.
    private func mobileMenuHandler(project: Project) -> MenuActionHandler {
        MenuActionHandler { action in
            switch action {
            case .command(let command):
                runMenuCommand(command)
            case .deepLink(let url):
                handleMenuDeepLink(url, project: project)
            }
        }
    }

    private func runMenuCommand(_ command: MenuActionCommand) {
        guard !isRunningMenuCommand else { return }
        // Only block behind the loading dialog for async commands; instant
        // commands (e.g. stop review) skip the scrim.
        let showsLoading = command.isAsync
        if showsLoading { isRunningMenuCommand = true }
        Task {
            defer { if showsLoading { isRunningMenuCommand = false } }
            do {
                let result = try await state.executeMenuCommand(command)
                threadMenuGeneration += 1
                await state.refreshSnapshot()
                if let threadId = result.threadId { selected = threadId }
                if let urlString = result.openURL, let url = URL(string: urlString) { openURL(url) }
            } catch {
                autopilotInfo = AutopilotMenuInfo(text: error.localizedDescription, isError: true)
            }
        }
    }

    /// Map a `rxcode://menu/…` deep link to the existing on-device autopilot UI
    /// (sheets / setup chats), so the phone presents its own UI rather than the
    /// Mac's.
    private func handleMenuDeepLink(_ url: URL, project: Project) {
        switch mobileMenuDeepLinkTarget(url) {
        case .secretsDownload:
            showingSecretsDownload = true
        case .releaseCreate:
            showingReleaseCreate = true
        case .setupChat(let prompt):
            autopilotSetupChat = AutopilotSetupChat(prompt: prompt)
        case nil:
            break
        }
    }

    /// Ask the Mac to open a PR for the project's current branch, then open it
    /// in the browser (mirrors the desktop briefing "Create PR" button).
    private func createPullRequest(project: Project, branch: String) {
        guard !isCreatingPR else { return }
        isCreatingPR = true
        Task {
            defer { isCreatingPR = false }
            do {
                let url = try await state.requestProjectCreatePullRequest(
                    projectId: project.id,
                    branch: branch
                )
                await state.refreshSnapshot()
                openURL(url)
            } catch {
                autopilotInfo = AutopilotMenuInfo(text: error.localizedDescription, isError: true)
            }
        }
    }

    /// Ask the Mac to start a `[Code Review]` thread reviewing the project's
    /// current branch (grounded in its briefing), then open it once it syncs.
    private func createBranchCodeReview(project: Project, branch: String) {
        guard !isCreatingReview else { return }
        isCreatingReview = true
        Task {
            defer { isCreatingReview = false }
            do {
                let threadId = try await state.requestProjectCreateCodeReview(
                    projectId: project.id,
                    branch: branch
                )
                await state.refreshSnapshot()
                selected = threadId
            } catch {
                autopilotInfo = AutopilotMenuInfo(text: error.localizedDescription, isError: true)
            }
        }
    }

    /// Ask the Mac to start a `[Code Review]` thread reviewing a single thread's
    /// changes (the manual equivalent of the built-in Code Review hook).
    private func createThreadCodeReview(sessionID: String) {
        Task {
            do {
                let threadId = try await state.requestThreadCreateCodeReview(sessionId: sessionID)
                await state.refreshSnapshot()
                selected = threadId
            } catch {
                autopilotInfo = AutopilotMenuInfo(text: error.localizedDescription, isError: true)
            }
        }
    }

    /// Ask the Mac to start a commit-only thread for all project changes, then
    /// open it once it syncs.
    private func commitProjectChanges(project: Project) {
        guard !isCommittingProject else { return }
        isCommittingProject = true
        Task {
            defer { isCommittingProject = false }
            do {
                let threadId = try await state.requestProjectCommitAll(projectId: project.id)
                await state.refreshSnapshot()
                selected = threadId
            } catch {
                autopilotInfo = AutopilotMenuInfo(text: error.localizedDescription, isError: true)
            }
        }
    }

    /// Ask the Mac to commit only the files recorded for a single thread.
    private func commitThreadFiles(sessionID: String) {
        Task {
            do {
                let threadId = try await state.requestThreadCommitFiles(sessionId: sessionID)
                await state.refreshSnapshot()
                selected = threadId
            } catch {
                autopilotInfo = AutopilotMenuInfo(text: error.localizedDescription, isError: true)
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if let project {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("New Group", systemImage: "person.2.badge.plus") { createGroup = true; showGroups = true }
                    Button("Project Groups", systemImage: "person.2") { createGroup = false; showGroups = true }
                    // The project's action items are now fetched from the Mac as
                    // serializable MenuItems (the same hook-built menu the desktop
                    // renders) and dispatched through the shared handler.
                    if projectMenuItems.isEmpty {
                        Button {} label: { Label("Loading…", systemImage: "hourglass") }
                            .disabled(true)
                    } else {
                        MenuItemsView(projectMenuItems)
                            .menuActionHandler(mobileMenuHandler(project: project))
                    }
                    Divider()
                    Button(role: .destructive) {
                        showingDeleteProjectConfirm = true
                    } label: {
                        Label("Delete Project", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 16, weight: .medium))
                }
                .accessibilityLabel("Project actions")
                .accessibilityIdentifier("project-actions-\(projectID.uuidString)")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                showingTasks = true
            } label: {
                Image(systemName: "checklist")
                    .font(.system(size: 16, weight: .medium))
            }
            .accessibilityLabel("Tasks")
            .accessibilityIdentifier("project-tasks-\(projectID.uuidString)")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                showingNewThread = true
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 16, weight: .medium))
            }
            .accessibilityLabel("New Thread")
            .accessibilityIdentifier("project-new-thread")
        }
    }

    // MARK: - Thread List

    private var threadList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if usesDesktopSearch {
                    desktopSearchResults
                } else {
                    ForEach(visible) { session in
                        // One stable lazy child per parent, including its expanded reviews.
                        VStack(spacing: 10) {
                            threadGroup(for: session)
                        }
                    }

                    if displayLimit < topLevelFiltered.count {
                        loadingIndicator
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .scrollIndicators(.never, axes: .vertical)
        .background(MobileCard.pageBackground)
        .scrollDismissesKeyboard(.interactively)
        .animation(.spring(duration: 0.3), value: filtered.map(\.id))
        .animation(.easeInOut(duration: 0.2), value: expandedReviewParentIds)
        .accessibilityIdentifier("thread-list-screen")
    }

    @ViewBuilder
    private var desktopSearchResults: some View {
        if state.isSearching {
            HStack(spacing: 8) {
                ProgressView()
                Text("Searching…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        } else if !desktopSearchHits.isEmpty {
            ForEach(desktopSearchHits) { hit in
                SearchThreadHitCard(
                    hit: hit,
                    project: projectsByID[hit.projectID]
                )
            }
        }
    }

    // MARK: - Context Menu

    @ViewBuilder
    private func threadContextMenu(for session: SessionSummary) -> some View {
        // Code review / commit / autopilot items come from the Mac as serializable
        // MenuItems (the same hook-built thread menu the desktop renders).
        let items = threadMenus[session.id] ?? []
        if !items.isEmpty, let project {
            MenuItemsView(items)
                .menuActionHandler(mobileMenuHandler(project: project))
            Divider()
        }

        Button {
            Task { await state.archiveThread(sessionID: session.id) }
        } label: {
            Label("Archive", systemImage: "archivebox")
        }

        Divider()

        Button(role: .destructive) {
            Task { await state.deleteThread(sessionID: session.id) }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    // MARK: - Loading Indicator

    private var loadingIndicator: some View {
        HStack {
            Spacer()
            ProgressView()
                .padding(.vertical, 20)
            Spacer()
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.tertiary)

            Text("No Threads")
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)

            Text("Start a new conversation to get help with your project.")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button {
                showingNewThread = true
            } label: {
                Label("New Thread", systemImage: "plus")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The slice of top-level threads currently rendered.
    private var visible: [SessionSummary] {
        Array(topLevelFiltered.prefix(displayLimit))
    }

    /// Top-level threads only — review children (`parentThreadId` pointing at a
    /// thread that is also in this list) are nested under their parent. A child
    /// whose parent isn't here falls back to the top level so it's never hidden.
    private var topLevelFiltered: [SessionSummary] {
        state.sessionListIndex.projects[projectID]?.roots ?? []
    }

    private var childrenByParent: [String: [SessionSummary]] {
        state.sessionListIndex.projects[projectID]?.children ?? [:]
    }

    /// A top-level thread row. When it owns review children, an in-card leading
    /// disclosure control (chevron + count) toggles the nested reviews — mirrors
    /// Android's `SessionCard`. Every card stays full-width and left-aligned.
    @ViewBuilder
    private func threadGroup(for session: SessionSummary) -> some View {
        let children = childrenByParent[session.id] ?? []
        let isExpanded = expandedReviewParentIds.contains(session.id)

        threadCard(for: session, reviewChildren: children, isReviewExpanded: isExpanded)

        if isExpanded {
            ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                threadCard(for: child, indentLevel: 1, titleOverride: "Review \(index + 1)")
            }
        }
    }

    private func threadCard(
        for session: SessionSummary,
        indentLevel: Int = 0,
        titleOverride: String? = nil,
        reviewChildren: [SessionSummary] = [],
        isReviewExpanded: Bool = false
    ) -> some View {
        MobileThreadCard(
            session: session,
            isSelected: usesSelection && selected == session.id,
            onSelect: {
                if usesSelection {
                    selected = session.id
                } else {
                    onOpenThread?(session.id)
                }
            },
            indentLevel: indentLevel,
            titleOverride: titleOverride,
            showLabelChip: indentLevel == 0,
            reviewCount: reviewChildren.count,
            isReviewExpanded: isReviewExpanded,
            isReviewStreaming: reviewChildren.contains { $0.isStreaming },
            onToggleReviews: reviewChildren.isEmpty ? nil : { toggleReviews(for: session.id) }
        )
        .onAppear {
            if indentLevel == 0, session.id == visible.last?.id { loadMore() }
        }
        .task(id: threadMenuRefreshKey(session)) {
            // Prefetch this thread's serializable menu from the Mac so the
            // synchronous `.contextMenu` builder has it ready. Re-keyed on the
            // thread's gating state so it refreshes after new file edits, etc.
            let key = threadMenuRefreshKey(session)
            guard threadMenuKeys[session.id] != key else { return }
            let start = ContinuousClock.now
            do {
                let items = try await state.fetchThreadMenu(sessionId: session.id)
                guard !Task.isCancelled, key == threadMenuRefreshKey(session) else { return }
                threadMenus[session.id] = items
                threadMenuKeys[session.id] = key
                Self.performanceLogger.debug("PERFORMANCE: mobile thread menu session=\(session.id, privacy: .public) items=\(items.count, privacy: .public) duration=\(String(describing: start.duration(to: .now)), privacy: .public)")
            } catch {
                guard !Task.isCancelled else { return }
                Self.performanceLogger.debug("PERFORMANCE: mobile thread menu failed session=\(session.id, privacy: .public)")
            }
        }
        .contextMenu {
            threadContextMenu(for: session)
        }
    }

    private func toggleReviews(for parentID: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            if expandedReviewParentIds.contains(parentID) {
                expandedReviewParentIds.remove(parentID)
            } else {
                expandedReviewParentIds.insert(parentID)
            }
        }
    }

    private var usesDesktopSearch: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var desktopSearchHits: [SearchHit] {
        state.searchThreadHits
    }

    private var projectsByID: [UUID: Project] {
        Dictionary(uniqueKeysWithValues: state.projects.map { ($0.id, $0) })
    }

    private func loadMore() {
        guard displayLimit < topLevelFiltered.count else { return }
        displayLimit = min(displayLimit + Self.pageSize, topLevelFiltered.count)
        Self.performanceLogger.debug("PERFORMANCE: mobile thread page visible=\(displayLimit, privacy: .public) total=\(topLevelFiltered.count, privacy: .public)")
    }

    private var filtered: [SessionSummary] {
        state.sessionListIndex.projects[projectID]?.sessions ?? []
    }
}

// MARK: - Search Modifier

private struct SessionsListSearchModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var searchText: String
    @Binding var displayLimit: Int
    let pageSize: Int
    let state: MobileAppState

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(
                    text: $searchText,
                    placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Global search"
                )
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .onChange(of: searchText) { _, newValue in
                    // Restart paging so search results always begin at the top.
                    displayLimit = pageSize
                    state.updateSearchQuery(newValue)
                }
                .onDisappear {
                    state.updateSearchQuery("")
                }
        } else {
            content
        }
    }
}
