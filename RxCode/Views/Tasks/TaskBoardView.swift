import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

/// The Tasks route — the app's landing surface.
///
/// Two levels, modelled on GitHub Projects: an all-projects overview that
/// groups each project's recent stories and tasks, and a per-project page
/// with customizable board/table views. Which one shows is
/// `WindowState.taskDetailProjectId`.
struct TaskBoardView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    @State private var sheet: TaskBoardSheet?
    @State private var isContentReady = false

    private var detailProject: Project? {
        guard let id = windowState.taskDetailProjectId else { return nil }
        return appState.taskBoardProjects.first { $0.id == id }
    }

    var body: some View {
        Group {
            if appState.taskBoardProjects.isEmpty {
                emptyProjectsState
            } else if !isContentReady {
                ProgressView(detailProject == nil ? "Loading projects…" : "Loading project…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier(detailProject == nil ? "task-overview-loading" : "task-project-loading")
            } else if let detailProject {
                TaskProjectDetailView(project: detailProject, sheet: $sheet)
                    .id(detailProject.id)
            } else {
                TaskOverviewView(sheet: $sheet)
            }
        }
        .background(ClaudeTheme.background)
        .task {
            // Give the navigation change a frame to paint before constructing
            // the project cards or detail page. The boards are loaded at launch.
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            isContentReady = true
        }
        .onChange(of: windowState.taskDetailProjectId, initial: true) { _, projectId in
            guard let projectId else { return }
            // Defer to the next main-actor turn. Opening a project page
            // rebuilds the window toolbar in this same update; switching the
            // project now would leave the rebuilt run-profile item showing
            // the previous project.
            Task { @MainActor in
                appState.focusProject(id: projectId, in: windowState)
            }
        }
        .sheet(item: $sheet) { payload in
            TaskFormSheet(payload: payload, defaultProjectId: defaultProjectId)
                .environment(appState)
                .environment(windowState)
        }
        .onChange(of: windowState.pendingTaskDetailId, initial: true) { _, taskId in
            guard let taskId else { return }
            windowState.pendingTaskDetailId = nil
            guard let projectId = windowState.taskDetailProjectId,
                  let task = appState.taskBoard(for: projectId).tasks.first(where: { $0.id == taskId }) else { return }
            sheet = .task(task)
        }
    }

    /// The project a newly-created item belongs to when its payload names a
    /// project that no longer exists.
    private var defaultProjectId: UUID {
        windowState.taskDetailProjectId
            ?? windowState.selectedProject?.id
            ?? appState.taskBoardProjects.first?.id
            ?? UUID()
    }

    private var emptyProjectsState: some View {
        let cloudProjects = appState.visibleUnopenedCloudProjects
        let hasHiddenProjects = !appState.hiddenUnopenedCloudProjects.isEmpty
        let showVisibility = !cloudProjects.isEmpty || hasHiddenProjects
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    emptyProjectsTitle
                    Spacer(minLength: 12)
                    emptyProjectsActions(showVisibility: showVisibility, visibilityLabelStyle: .titleAndIcon)
                }
                VStack(alignment: .leading, spacing: 12) {
                    emptyProjectsTitle
                    ViewThatFits(in: .horizontal) {
                        emptyProjectsActions(showVisibility: showVisibility, visibilityLabelStyle: .titleAndIcon)
                        emptyProjectsActions(showVisibility: showVisibility, visibilityLabelStyle: .iconOnly)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)

            ClaudeThemeDivider()

            if cloudProjects.isEmpty {
                ContentUnavailableView(
                    hasHiddenProjects ? "Project cards are hidden" : "No projects yet",
                    systemImage: hasHiddenProjects ? "eye.slash" : "folder.badge.plus",
                    description: hasHiddenProjects
                        ? Text("Restore your cloud projects from Project Cards.")
                        : Text("Create a project to start tracking tasks.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Cloud Projects")
                                .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                                .accessibilityAddTraits(.isHeader)
                            Text("Open a cloud project in a folder on this Mac to see and run its tasks.")
                                .font(.system(size: ClaudeTheme.size(12)))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12)], spacing: 12) {
                            ForEach(cloudProjects) { cloud in
                                CloudProjectCard(cloud: cloud)
                            }
                        }
                    }
                    .frame(maxWidth: 1_120, alignment: .leading)
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .accessibilityIdentifier("task-board-cloud-projects")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            AnalyticsService.shared.log(.taskDashboardOpened)
        }
    }

    private var emptyProjectsTitle: some View {
        Text("Projects")
            .font(.system(size: ClaudeTheme.size(23), weight: .semibold))
            .foregroundStyle(ClaudeTheme.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }

    private func emptyProjectsActions<Style: LabelStyle>(
        showVisibility: Bool,
        visibilityLabelStyle: Style
    ) -> some View {
        HStack(spacing: 8) {
            if showVisibility {
                TaskProjectVisibilityButton()
                    .labelStyle(visibilityLabelStyle)
            }

            Button {
                windowState.newProjectPrefersCloud = false
                windowState.showNewProjectSheet = true
            } label: {
                Label("New Project", systemImage: "plus")
            }
            .buttonStyle(ClaudeAccentButtonStyle())
            .accessibilityIdentifier("task-board-new-project")
        }
        .fixedSize()
    }
}

// MARK: - Overview

/// Every project's stories, grouped by project. Each group shows the most
/// recently active stories; a story's tasks open in a sheet, and the full
/// board lives on the project page.
struct TaskOverviewView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    @Binding var sheet: TaskBoardSheet?
    @State private var performance = StoryBoardPerformanceLog()
    @State private var keyword = ""
    /// The story whose task sheet is open.
    @State private var storySheet: ProjectStory?
    @State private var hiddenCardFeedback: Project?

    /// How many stories each project group shows before "View all".
    static let previewLimit = 10
    /// Cards share a width and fit inside the viewport when the inspector is open.
    static let cardWidth: CGFloat = 360
    static let cardSpacing: CGFloat = 16
    private static let cardInset: CGFloat = 16

    private static func cardWidth(in viewportWidth: CGFloat) -> CGFloat {
        min(cardWidth, max(0, viewportWidth - 2 * cardInset))
    }

    private var newItemProjectId: UUID {
        windowState.selectedProject?.id ?? appState.taskBoardProjects.first?.id ?? UUID()
    }

    var body: some View {
        #if DEBUG
        let _ = Self._logChanges()
        #endif
        let _ = performance.record("overview-body")
        let visibleProjects = visibleProjects
        let isSearching = !keyword.trimmingCharacters(in: .whitespaces).isEmpty
        VStack(spacing: 0) {
            header
            ClaudeThemeDivider()
            TaskFilterField(text: $keyword)
                .padding([.horizontal, .top], 16)

            if visibleProjects.isEmpty && (isSearching || appState.visibleUnopenedCloudProjects.isEmpty) {
                Text(isSearching ? "No stories match “\(keyword)”." : "All project cards are hidden. Restore them from Project Cards.")
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(ClaudeTheme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Horizontal only: each card fills the page height and scrolls
                // its own rows, like a GitHub Projects board column.
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: Self.cardSpacing) {
                        ForEach(visibleProjects) { project in
                            TaskProjectSection(
                                project: project,
                                keyword: keyword,
                                sheet: $sheet,
                                storySheet: $storySheet,
                                onHide: {
                                    appState.hiddenTaskProjectIds.insert(project.id)
                                    hiddenCardFeedback = project
                                }
                            )
                                .containerRelativeFrame(.horizontal) { width, _ in Self.cardWidth(in: width) }
                                .frame(maxHeight: .infinity)
                                .transition(.scale(scale: 0.96).combined(with: .opacity))
                        }
                        // Cloud projects from other devices that have no
                        // folder on this Mac yet.
                        if keyword.trimmingCharacters(in: .whitespaces).isEmpty {
                            ForEach(appState.visibleUnopenedCloudProjects) { cloud in
                                CloudProjectCard(cloud: cloud)
                                    .containerRelativeFrame(.horizontal) { width, _ in Self.cardWidth(in: width) }
                                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                            }
                        }
                    }
                    .padding(Self.cardInset)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    // Filtering drops non-matching projects; the rest slide
                    // together instead of jumping.
                    .taskBoardAnimation(value: visibleProjects.map(\.id))
                }
                .onScrollGeometryChange(for: CGPoint.self) { geometry in
                    geometry.contentOffset
                } action: { _, offset in
                    performance.recordScrollOffset(offset)
                }
                .onScrollPhaseChange { oldPhase, newPhase in
                    performance.log("overview scroll \(oldPhase) -> \(newPhase) projects=\(visibleProjects.count)")
                    if newPhase == .idle { performance.flush(scope: "overview") }
                }
                .defaultScrollAnchor(.leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .accessibilityIdentifier("task-overview-projects")
            }
        }
        .background(backdrop)
        .task { await performance.monitor(scope: "overview") }
        .onDisappear { performance.flush(scope: "overview") }
        .overlay(alignment: .topTrailing) {
            if let project = hiddenCardFeedback {
                HStack(spacing: 12) {
                    Label("\(project.name) hidden", systemImage: "checkmark.circle.fill")
                        .lineLimit(2)
                    Button("Undo") {
                        appState.hiddenTaskProjectIds.remove(project.id)
                        hiddenCardFeedback = nil
                    }
                }
                .font(.callout)
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .padding(12)
                .accessibilityIdentifier("task-project-hidden-status")
            }
        }
        .task(id: hiddenCardFeedback?.id) {
            guard hiddenCardFeedback != nil else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            hiddenCardFeedback = nil
        }
        .onAppear {
            AnalyticsService.shared.log(.taskDashboardOpened)
        }
        .sheet(item: $storySheet) { story in
            StoryTasksSheet(storyId: story.id, projectId: story.projectId)
                .environment(appState)
                .environment(windowState)
        }
    }

    /// A soft accent wash behind the cards so the glass has something to
    /// refract; a flat fill makes Liquid Glass read as a plain grey panel.
    private var backdrop: some View {
        ZStack {
            ClaudeTheme.background
            RadialGradient(
                colors: [ClaudeTheme.accent.opacity(0.14), .clear],
                center: .topLeading,
                startRadius: 0,
                endRadius: 700
            )
            RadialGradient(
                colors: [ClaudeTheme.statusRunning.opacity(0.08), .clear],
                center: .bottomTrailing,
                startRadius: 0,
                endRadius: 600
            )
        }
        .ignoresSafeArea()
    }

    /// While filtering, projects with no match drop out so results stay dense.
    private var visibleProjects: [Project] {
        let start = DispatchTime.now().uptimeNanoseconds
        defer { performance.record("visible-projects", since: start) }
        let trimmed = keyword.trimmingCharacters(in: .whitespaces)
        let projects = appState.taskBoardProjects.filter { !appState.hiddenTaskProjectIds.contains($0.id) }
        guard !trimmed.isEmpty else { return projects }
        return projects.filter { !appState.recentStories(for: $0.id, keyword: trimmed).isEmpty }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(labelStyle: .titleAndIcon, compact: false)
            headerRow(labelStyle: .iconOnly, compact: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func headerRow<Style: LabelStyle>(labelStyle: Style, compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tasks")
                    .font(.system(size: ClaudeTheme.size(16), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                if !compact {
                    Text("All projects")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
            }
            .lineLimit(1)

            Spacer(minLength: 0)

            TaskProjectVisibilityButton()
                .labelStyle(labelStyle)

            Menu {
                Button {
                    windowState.newProjectPrefersCloud = false
                    windowState.showNewProjectSheet = true
                } label: {
                    Label("New Project…", systemImage: "laptopcomputer")
                }
                Button {
                    windowState.newProjectPrefersCloud = true
                    windowState.showNewProjectSheet = true
                } label: {
                    Label("New Cloud Project…", systemImage: "icloud")
                }
                if appState.isSignedIn {
                    Divider()
                    Button {
                        Task { await appState.refreshCloudProjectsAndBoards() }
                    } label: {
                        Label("Refresh Cloud Projects", systemImage: "arrow.clockwise.icloud")
                    }
                }
            } label: {
                Label("Project", systemImage: "folder.badge.plus")
                    .labelStyle(labelStyle)
            }
            .menuStyle(.button)
            .menuIndicator(compact ? .hidden : .automatic)
            .buttonStyle(.bordered)
            .fixedSize()
            .help("Create a project on this Mac or in the cloud")
            .accessibilityIdentifier("task-board-project-menu")

            Menu {
                TaskCreationMenuItems(
                    onNewTask: { openNewTask(mode: $0) },
                    onNewStory: { openNewStory(mode: $0) }
                )
            } label: {
                Label("New", systemImage: "plus")
                    .labelStyle(labelStyle)
            }
            .menuStyle(.button)
            .menuIndicator(compact ? .hidden : .automatic)
            .buttonStyle(.borderedProminent)
            .fixedSize()
            .help("New task or story, written with AI or in a form")
            .accessibilityIdentifier("task-board-add")
            .background {
                // Menu items don't register key equivalents, so keep ⇧⌘N on a hidden button.
                Button("") { openNewTask(mode: nil) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
        .controlSize(compact ? .small : .regular)
    }

    private func openNewStory(mode: TaskCreationMode?) {
        sheet = .story(ProjectStory(projectId: newItemProjectId, title: ""), mode: mode)
    }

    private func openNewTask(mode: TaskCreationMode?) {
        sheet = .task(ProjectTask(
            projectId: newItemProjectId,
            title: "",
            status: appState.taskBoard(for: newItemProjectId).firstColumn.id
        ), mode: mode)
    }
}

// MARK: - Story card

/// A story on the overview, as an interactive Liquid Glass card: title,
/// description, rolled-up status and child-task progress. Tapping opens the
/// story's task sheet.
struct StoryGlassCard: View {
    let story: ProjectStory
    let board: TaskBoard
    let rollup: StoryRollup
    let onOpen: () -> Void

    @State private var isHovering = false

    var body: some View {
        let status = board.column(for: rollup.status)
        let progress = rollup.progress
        let isActive = progress.active > 0
        let shape = RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium)
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                        .foregroundStyle(story.tint)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(story.tint.opacity(0.15))
                        )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(story.title.isEmpty ? String(localized: "Untitled story") : story.title)
                            .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        let details = story.details.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !details.isEmpty {
                            // Stripped, not rendered: descriptions are Markdown
                            // and a two-line card preview has no room for block
                            // layout — raw syntax would just eat the preview.
                            Text(stripMarkdown(details))
                                .font(.system(size: ClaudeTheme.size(11)))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }

                    Spacer(minLength: 0)
                    TaskPill(text: status.name, icon: status.systemImage, tint: status.tint)
                        .fixedSize()
                        .id(status.id)
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }

                let pills = TaskClassificationPills(story: story, board: board)
                if pills.hasContent {
                    FlowLayout(spacing: 4) { pills }
                }

                StoryProgressBar(progress: progress, board: board)
                    .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: shape)
        .overlay(
            shape.strokeBorder(
                (board.firstChatColumn?.tint ?? ClaudeTheme.accent).opacity(isActive ? 0.45 : 0),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
        .scaleEffect(isHovering ? 1.012 : 1)
        .onHover { isHovering = $0 }
        .taskBoardAnimation(TaskBoardMotion.feedback, value: isHovering)
        .taskBoardAnimation(value: isActive)
        .accessibilityIdentifier("task-story-card-\(story.id.uuidString)")
    }
}

// MARK: - Project card drag

/// The drag payload of a project card on the overview.
///
/// A dedicated `Transferable`, like the column and view-tab drags: story cards
/// live inside the drop target, so the payloads have to be distinguishable by
/// type for a drop to mean only one thing.
struct TaskProjectTransfer: Codable, Sendable, Transferable {
    let projectId: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .rxCodeTaskProject)
    }
}

extension UTType {
    /// Declared in the app's Info.plist (`UTExportedTypeDeclarations`).
    static let rxCodeTaskProject = UTType(exportedAs: "com.rxlab.RxCode.task-project")
}
