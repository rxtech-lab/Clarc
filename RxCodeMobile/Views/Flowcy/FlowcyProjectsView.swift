import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// The project directory owns no split navigation; selecting a project opens its workspace.
struct FlowcyProjectsView: View {
    @Environment(MobileCloudState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selected: CloudProject?
    @State private var search = ""
    @State private var loading = false
    @State private var error: String?
    @State private var creating = false
    @State private var showingOrder = false
    @State private var feedback: String?
    @State private var ciByRepository: [String: ProjectCIStatus] = [:]
    @State private var releaseByRepository: [String: ReleaseRepoStatus] = [:]
    @State private var summaryLoading = false
    @State private var refreshID = UUID()
    @AppStorage("mobile.flowcy.projectOrder") private var savedProjectOrders = Data()

    private var orderScope: String { cloud.accountID ?? "signed-in" }

    private var orderedProjects: [CloudProject] {
        let orders = (try? JSONDecoder().decode([String: [String]].self, from: savedProjectOrders)) ?? [:]
        let ranks = Dictionary((orders[orderScope] ?? []).enumerated().map { ($0.element, $0.offset) },
                               uniquingKeysWith: { first, _ in first })
        return cloud.projects.enumerated().sorted { lhs, rhs in
            let left = ranks[lhs.element.id] ?? Int.max
            let right = ranks[rhs.element.id] ?? Int.max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    private var projects: [CloudProject] {
        orderedProjects.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)
            || ($0.repositoryFullName?.localizedCaseInsensitiveContains(search) ?? false) }
    }

    var body: some View {
        NavigationStack {
            directory
        }
        .fullScreenCover(item: $selected) { project in
            // Give the split workspace its own navigation hierarchy while keeping
            // the directory mounted, including its search and scroll position.
            FlowcyProjectWorkspace(project: project) {
                MobileHaptics.buttonTap()
                selected = nil
            }
        }
    }

    private var directory: some View {
        Group {
            if loading && cloud.projects.isEmpty {
                ProgressView("Loading projects…")
            } else if let error, cloud.projects.isEmpty {
                ContentUnavailableView {
                    Label("Unable to Load Projects", systemImage: "exclamationmark.triangle")
                } description: { Text(error) } actions: {
                    Button("Retry") { Task { await reload() } }
                }
            } else if projects.isEmpty {
                ContentUnavailableView(search.isEmpty ? "No Projects" : "No Matching Projects",
                                       systemImage: "folder",
                                       description: Text(search.isEmpty ? "Create a project to get started." : "Try another search."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if search.isEmpty { summaryStrip }
                        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 14) {
                            ForEach(projects) { project in
                                projectButton(project)
                                    .frame(minHeight: sizeClass == .regular ? 190 : 0)
                                    .mobileReorderItem()
                            }
                            .mobileReorderable()
                        }
                        .mobileReorderContainer(for: CloudProject.self, move: reorderProjects)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                }
                .background(MobileCard.pageBackground)
                .refreshable { await reload() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Projects")
        .searchable(text: $search, prompt: "Search projects")
        .toolbar {
            FlowcyRemoteToolbar(showsCall: true)
            ToolbarItem(placement: .primaryAction) {
                Button("Reorder Projects", systemImage: "arrow.up.arrow.down") {
                    MobileHaptics.buttonTap()
                    showingOrder = true
                }
                .disabled(cloud.projects.count < 2)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("New Project", systemImage: "plus") {
                    MobileHaptics.buttonTap()
                    creating = true
                }
            }
        }
        .sheet(isPresented: $creating) {
            FlowcyProjectForm { await reload() }.mobileSheetPresentation()
        }
        .sheet(isPresented: $showingOrder) {
            projectOrderSheet.mobileSheetPresentation()
        }
        .mobileStatusToast($feedback)
        .task(id: cloud.accountID) { await reload() }
    }

    private func projectButton(_ project: CloudProject) -> some View {
        Button {
            MobileHaptics.buttonTap()
            selected = project
        } label: {
            FlowcyProjectCard(
                project: project,
                ci: ciByRepository[project.repositoryFullName?.lowercased() ?? ""],
                release: releaseByRepository[project.repositoryFullName?.lowercased() ?? ""],
                loading: summaryLoading,
                refreshID: refreshID
            )
        }
        .buttonStyle(MobileCardButtonStyle(rail: rail(for: project)))
        .accessibilityIdentifier("flowcy-project-\(project.id)")
        .accessibilityHint("Opens the project. Long press and drag to reorder.")
        .mobileLegacyDrag("flowcy-project:\(project.id)")
        .mobileLegacyDrop { items, _ in
            guard let item = items.first, item.hasPrefix("flowcy-project:") else { return false }
            let moved = String(item.dropFirst("flowcy-project:".count))
            var order = orderedProjects
            guard moved != project.id,
                  let source = order.firstIndex(where: { $0.id == moved }),
                  let target = order.firstIndex(where: { $0.id == project.id }) else { return false }
            order.insert(order.remove(at: source), at: target)
            saveOrder(order)
            return true
        }
    }

    private var gridColumns: [GridItem] {
        sizeClass == .regular
            ? [GridItem(.adaptive(minimum: 280), spacing: 14, alignment: .top)]
            : [GridItem(.flexible(), alignment: .top)]
    }

    /// A failing default branch is the one state worth flagging from the grid.
    private func rail(for project: CloudProject) -> Color? {
        ciByRepository[project.repositoryFullName?.lowercased() ?? ""]?.overallState == .failure ? .red : nil
    }

    private var summaryStrip: some View {
        let statuses = cloud.projects.compactMap { ciByRepository[$0.repositoryFullName?.lowercased() ?? ""] }
        let failing = statuses.filter { $0.overallState == .failure }.count
        let passing = statuses.filter { $0.overallState == .success }.count
        let linked = cloud.projects.filter { $0.repositoryFullName != nil }.count
        return HStack(spacing: 10) {
            summaryTile(value: cloud.projects.count, label: "Projects", systemImage: "square.grid.2x2", tint: ClaudeTheme.accent)
            summaryTile(value: linked, label: "Repositories", systemImage: "chevron.left.forwardslash.chevron.right", tint: .indigo)
            if failing > 0 {
                summaryTile(value: failing, label: "Failing CI", systemImage: "xmark.octagon", tint: .red)
            } else {
                summaryTile(value: passing, label: "Passing CI", systemImage: "checkmark.seal", tint: .green)
            }
        }
    }

    private func summaryTile(value: Int, label: LocalizedStringKey, systemImage: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(tint)
            Text(value, format: .number)
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mobileCardSurface()
        .accessibilityElement(children: .combine)
    }

    private func reorderProjects(_ sources: [String], before target: String?) {
        guard let order = mobileReordered(orderedProjects, moving: sources, before: target) else { return }
        saveOrder(order)
    }

    private var projectOrderSheet: some View {
        NavigationStack {
            List {
                ForEach(orderedProjects) { project in
                    Label(project.title, systemImage: "folder")
                }
                .onMove { source, destination in
                    var order = orderedProjects
                    order.move(fromOffsets: source, toOffset: destination)
                    saveOrder(order)
                }
            }
            .environment(\.editMode, .constant(.active))
            .overlay {
                if orderedProjects.isEmpty {
                    ContentUnavailableView("No Projects", systemImage: "folder")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Reorder Projects")
            .navigationBarTitleDisplayMode(.inline)
            .mobileStatusToast($feedback)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        MobileHaptics.buttonTap()
                        showingOrder = false
                    }
                }
            }
        }
    }

    private func saveOrder(_ projects: [CloudProject]) {
        var orders = (try? JSONDecoder().decode([String: [String]].self, from: savedProjectOrders)) ?? [:]
        orders[orderScope] = projects.map(\.id)
        guard let data = try? JSONEncoder().encode(orders) else { return }
        withAnimation(.snappy) { savedProjectOrders = data }
        MobileHaptics.buttonTap()
        feedback = "Project order saved"
    }

    private func reload() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            try await state.refreshCloudTaskProjects()
            try Task.checkCancellation()
            refreshID = UUID()
            summaryLoading = true
            ciByRepository = [:]
            releaseByRepository = [:]
            defer { summaryLoading = false }
            let repositories = Array(Set(cloud.projects.compactMap(\.repositoryFullName).map { $0.lowercased() }))
            async let ci: () = loadCI(repositories)
            async let releases: () = loadReleases(repositories)
            _ = await (ci, releases)
        } catch {
            guard !MobileCloudState.isCancellation(error) else { return }
            self.error = error.localizedDescription
        }
    }

    private func loadCI(_ repositories: [String]) async {
        let account = cloud.accountID
        let queries = repositories.compactMap { repository -> CIStatusQuery? in
            let parts = repository.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return CIStatusQuery(owner: parts[0], repo: parts[1], branch: nil)
        }
        guard !queries.isEmpty else { return }
        do {
            let response = try await AutopilotService(rxAuth: .shared).batchCIStatus(queries)
            try Task.checkCancellation()
            guard account == cloud.accountID else { return }
            ciByRepository = Dictionary(response.results.map { ("\($0.owner)/\($0.repo)".lowercased(), $0) },
                                        uniquingKeysWith: { first, _ in first })
        } catch { /* Cards distinguish unavailable data from an empty CI history. */ }
    }

    private func loadReleases(_ repositories: [String]) async {
        let account = cloud.accountID
        guard !repositories.isEmpty else { return }
        do {
            let statuses = try await ReleaseService(rxAuth: .shared).statuses(forRepos: repositories)
            try Task.checkCancellation()
            guard account == cloud.accountID else { return }
            releaseByRepository = Dictionary(statuses.map { ($0.fullName.lowercased(), $0) },
                                             uniquingKeysWith: { first, _ in first })
        } catch { /* A missing response is shown as unavailable, never as no releases. */ }
    }
}

enum FlowcyProjectSection: String, CaseIterable, Identifiable {
    case overview = "Overview", tasks = "Tasks", docs = "Documentation"
    case issues = "Issues", pullRequests = "Pull Requests", sessions = "Agent Chat"
    case actions = "CI", updates = "Dependency & CI Updates", releases = "Releases", secrets = "Secrets"
    var id: Self { self }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .tasks: "checklist"
        case .docs: "book"
        case .issues: "exclamationmark.circle"
        case .pullRequests: "arrow.triangle.pull"
        case .sessions: "bubble.left.and.bubble.right"
        case .actions: "gearshape.2"
        case .updates: "arrow.triangle.2.circlepath"
        case .releases: "shippingbox"
        case .secrets: "key"
        }
    }
    var tint: Color {
        switch self {
        case .overview, .tasks: .blue
        case .docs: .teal
        case .issues: .green
        case .pullRequests: .purple
        case .sessions: .pink
        case .actions: .orange
        case .updates: .cyan
        case .releases: .indigo
        case .secrets: .brown
        }
    }
}

enum FlowcyProjectQuickAction: String, Identifiable {
    case release, ci, dependencies
    var id: Self { self }
    var section: FlowcyProjectSection { self == .release ? .releases : .updates }
    var repoAction: MobileCIRepoAction? {
        switch self {
        case .release: nil
        case .ci: .scanCI
        case .dependencies: .scanDependencies
        }
    }
}

private struct FlowcyProjectWorkspace: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.flowcyRemoteActions) private var remoteActions
    let project: CloudProject
    let onClose: () -> Void
    @State private var selection: FlowcyProjectSection? = .overview
    @State private var quickAction: FlowcyProjectQuickAction?
    @State private var quickToast: String?

    private var sections: [FlowcyProjectSection] {
        project.repositoryFullName == nil ? [.overview, .tasks, .docs] : FlowcyProjectSection.allCases
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Project") {
                    sidebarLinks([.overview, .tasks, .docs])
                }
                if project.repositoryFullName != nil {
                    Section("Collaboration") {
                        sidebarLinks([.issues, .pullRequests, .sessions])
                    }
                    Section("Delivery") {
                        sidebarLinks([.actions, .updates, .releases])
                    }
                    Section("Security") {
                        sidebarLinks([.secrets])
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle(project.title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Projects", systemImage: "chevron.left", action: onClose)
                        .accessibilityIdentifier("flowcy-close-project")
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 340)
        } detail: {
            NavigationStack {
                Group {
                    if let selection { destination(selection) }
                    else {
                        ContentUnavailableView("Select a Feature", systemImage: "square.grid.2x2")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .toolbar { FlowcyRemoteToolbar() }
            }
            // A sidebar selection owns its entire stack, including pushed resource details.
            .id(selection)
        }
        .navigationSplitViewStyle(.balanced)
        .mobileStatusToast($quickToast)
        .onChange(of: selection) { _, _ in MobileHaptics.buttonTap() }
        .sheet(item: $quickAction) { action in
            NavigationStack {
                FlowcyProjectRepositoryView(project: project, section: action.section, isQuickAction: true, repoAction: action.repoAction,
                                            onQuickActionFinished: { quickToast = $0 })
                    .toolbar {
                        // The release picker has its own Cancel; CI actions own the trailing menu.
                        if action != .release {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { MobileHaptics.buttonTap(); quickAction = nil }
                            }
                        }
                    }
            }.mobileSheetPresentation()
        }
    }

    private func sidebarLinks(_ sections: [FlowcyProjectSection]) -> some View {
        ForEach(sections) { section in
            NavigationLink(value: section) { Label(section.rawValue, systemImage: section.icon) }
                .accessibilityIdentifier("flowcy-section-\(section.id)")
        }
    }

    @ViewBuilder private func destination(_ section: FlowcyProjectSection) -> some View {
        switch section {
        case .overview:
            FlowcyProjectOverview(project: project, sections: sections, navigate: { section in
                selection = section
            }, openAction: openAction)
        case .tasks:
            if let local = state.taskProjects.first(where: { $0.cloudId == project.id }) {
                MobileTaskBoardView(projectID: local.id, onOpenChat: { _ in remoteActions?.open() }, isModal: false)
                    .modifier(MobileTaskDestinations(onOpenChat: { _ in remoteActions?.open() }))
            } else {
                ContentUnavailableView("Project Unavailable", systemImage: "folder")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .actions:
            if let repository = project.repositoryFullName {
                FlowcyCIStatusView(repositoryFullName: repository)
            }
        case .issues, .pullRequests, .sessions:
            FlowcyResourceView(title: section.rawValue, path: resourcePath(section), repositoryFullName: project.repositoryFullName)
        default:
            FlowcyProjectRepositoryView(project: project, section: section)
        }
    }

    private func openAction(_ action: FlowcyProjectQuickAction) {
        MobileHaptics.buttonTap()
        quickAction = action
    }

    private func resourcePath(_ section: FlowcyProjectSection) -> String {
        switch section {
        case .issues: "issues"
        case .pullRequests: "pull-requests"
        default: "sessions?paginated=true"
        }
    }
}

/// Resolve an existing feature registration before opening its dedicated detail screen.
private struct FlowcyProjectRepositoryView: View {
    @EnvironmentObject private var state: MobileAppState
    let project: CloudProject
    let section: FlowcyProjectSection
    var isQuickAction = false
    var repoAction: MobileCIRepoAction? = nil
    /// Reports a finished quick action after its sheet closes itself.
    var onQuickActionFinished: ((String) -> Void)? = nil
    @State private var docs: DocsRepo?
    @State private var release: ReleaseRepo?
    @State private var watched: WatchedRepo?
    @State private var ciOverview: CIRepositoryOverview?
    @State private var releaseWorkflows: [MobileReleaseWorkflow] = []
    @State private var releaseStatus: String?
    @State private var showingSetup = false
    @State private var setupAction: MobileCIRepoAction?
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        Group {
            if section == .secrets, let repository = project.repositoryFullName {
                MobileSecretsRepoView(repoFullName: repository)
            } else if let docs { MobileDocsRepoDetailView(repo: docs) }
            else if let release {
                if isQuickAction {
                    MobileReleaseWorkflowPicker(repo: release, workflows: releaseWorkflows) { message in
                        MobileHaptics.connected()
                        onQuickActionFinished?(message)
                    }
                } else { MobileReleaseRepoDetailView(repo: release) { await load() } }
            }
            else if let watched {
                // Re-identify after setup so a freshly watched repository opens its automation settings.
                MobileCIRepoDetailView(repo: watched, overview: ciOverview, initialAction: repoAction ?? setupAction) { await load() }
                    .id(watched.id + (setupAction?.rawValue ?? ""))
            }
            else if loading { ProgressView("Loading project…") }
            else {
                ContentUnavailableView {
                    Label(error == nil ? "Feature Not Configured" : "Unable to Load Feature", systemImage: section.icon)
                } description: {
                    Text(error ?? "This repository is not registered for \(section.rawValue.lowercased()) in your Flowcy account. Set it up to get started.")
                } actions: {
                    if error != nil { Button("Retry") { Task { await load() } } }
                    if error == nil, project.repositoryFullName != nil,
                       section == .releases || section == .updates {
                        Button("Set Up \(section.rawValue)") {
                            MobileHaptics.buttonTap()
                            showingSetup = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(section.rawValue)
        .overlay(alignment: .topTrailing) {
            if let releaseStatus {
                Label(releaseStatus, systemImage: "checkmark.circle.fill")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding()
            }
        }
        .sheet(isPresented: $showingSetup) {
            FlowcyProjectFeatureSetup(project: project, section: section) {
                // Like the dashboard, continue straight into automation after watching.
                if section == .updates { setupAction = .automation }
                await load()
                releaseStatus = "\(section.rawValue) enabled."
            }.mobileSheetPresentation()
        }
        .task { await load() }
    }

    /// Repeated cursors are a loading failure, not evidence that setup is missing.
    private func validateNextPage(_ cursor: String?, visited: inout Set<String>) throws {
        try Task.checkCancellation()
        if let cursor, !visited.insert(cursor).inserted {
            throw FlowcyError.message("Could not finish loading repository settings. Please try again.")
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            switch section {
            case .docs:
                docs = nil
                var cursor: String?
                var visited = Set<String>()
                repeat {
                    let page = try await state.listDocsRepos(search: "", cursor: cursor)
                    docs = page.items.first { $0.id == project.id }
                    cursor = page.pagination?.hasMore == true ? page.pagination?.nextCursor : nil
                    if docs != nil { break }
                    try validateNextPage(cursor, visited: &visited)
                } while cursor != nil
            case .releases:
                release = nil
                releaseWorkflows = []
                var cursor: String?
                var visited = Set<String>()
                repeat {
                    let page = try await state.listReleaseRepos(cursor: cursor)
                    release = page.items.first { project.matchesRepository($0.repositoryFullName) }
                    cursor = page.pagination?.hasMore == true ? page.pagination?.nextCursor : nil
                    if release != nil { break }
                    try validateNextPage(cursor, visited: &visited)
                } while cursor != nil
                if isQuickAction, let release {
                    releaseWorkflows = MobileReleaseWorkflow.releaseOrder(
                        try await state.listReleaseWorkflows(repoId: release.id).filter(\.hasWorkflowDispatch))
                }
            case .updates:
                watched = nil
                ciOverview = nil
                guard let repository = project.repositoryFullName else { break }
                let overview = try await state.watchedRepoOverview(repository: repository)
                try Task.checkCancellation()
                ciOverview = overview
                watched = overview.repository
            default: break
            }
        } catch { guard !MobileCloudState.isCancellation(error) else { return }; self.error = error.localizedDescription }
    }
}
