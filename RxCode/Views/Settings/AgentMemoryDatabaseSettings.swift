import RxCodeCore
import SwiftUI

struct AgentMemoryDatabaseSettings: View {
    private struct AgentRow: Identifiable {
        let id: String
        let name: String
        let scopes: [MemoryDatabaseScope]
    }

    private struct MigrationSelection: Identifiable {
        let id = UUID()
        let scopes: [MemoryDatabaseScope]
    }

    @Environment(AppState.self) private var app
    @State private var selectedDefault = MemoryDatabase.sqlite
    @State private var savedDefault = MemoryDatabase.sqlite
    @State private var overrides: [String: MemoryDatabase] = [:]
    @State private var statuses: [MemoryDatabaseScope: MemoryRouteStatus] = [:]
    @State private var agents: [AgentRow] = []
    @State private var selection: MigrationSelection?
    @State private var mappingProject: UUID?
    @State private var showSignIn = false
    @State private var working = false
    @State private var feedback: String?
    @State private var confirmSwitch = false
    @State private var switchScopes: [MemoryDatabaseScope] = []
    @State private var impact: [AgentRow] = []

    private var router: MemoryDatabaseRouter { app.agentMemoryDatabase }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Agent Memory Database").font(.headline)
            Picker("Global Default", selection: $selectedDefault) {
                databaseOptions
            }
            .fixedSize()
            .onChange(of: selectedDefault) { _, choice in
                guard choice != savedDefault else { return }
                impact = agents.filter { overrides[$0.id] == nil }
                perform {
                    try await router.setDefault(choice, scopes: impact.flatMap(\.scopes))
                }
            }

            if !impact.isEmpty {
                let pending = impact.flatMap(\.scopes).filter(needsSwitch)
                let explicit = agents.filter { overrides[$0.id] != nil }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Affects \(impact.count) agents following the default: \(impact.map(\.name).joined(separator: ", "))")
                    if !explicit.isEmpty {
                        Text("Overrides kept: \(explicit.map { "\($0.name) (\(overrides[$0.id]?.title ?? ""))" }.joined(separator: ", "))")
                            .foregroundStyle(.secondary)
                    }
                    if !pending.isEmpty {
                        HStack {
                            Button("Migrate All Affected (\(impact.filter { $0.scopes.contains(where: needsSwitch) }.count))") { openMigration(pending) }
                            Button("Switch Without Migrating") { requestSwitch(pending) }
                        }
                    }
                }
                .font(.callout)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            }

            ForEach(agents) { agent in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(agent.name).fontWeight(.medium)
                        Spacer()
                        Picker("Database for \(agent.name)", selection: Binding(
                            get: { overrides[agent.id] }, set: { choice in
                                perform { try await router.setOverride(choice, agent: agent.id, scopes: agent.scopes) }
                            }
                        )) {
                            Text("Use Global Default").tag(nil as MemoryDatabase?)
                            ForEach(MemoryDatabase.allCases) { database in
                                Text(database.title).tag(Optional(database))
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    if agent.scopes.isEmpty {
                        Text("\((overrides[agent.id] ?? savedDefault).title) · Applies when this agent opens a project")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(agent.scopes, id: \.self) { scope in
                        if let status = statuses[scope] { scopeRow(status, showProject: agent.scopes.count > 1) }
                    }
                }
                if agent.id != agents.last?.id { Divider() }
            }
        }
        .task(id: app.activeWorkspace.id) { await refresh() }
        .onChange(of: app.rxAuth.isAuthenticated) { Task { await refresh() } }
        .sheet(item: $selection, onDismiss: { Task { await refresh() } }) { selection in
            AgentMemoryMigrationSheet(scopes: selection.scopes, router: router) { scope in
                let name = agents.first(where: { $0.id == scope.agent })?.name ?? scope.agent
                return "\(name) · \(scopeLabel(scope))"
            }
        }
        .sheet(isPresented: $showSignIn, onDismiss: { Task { await refresh() } }) {
            RxAuthSignInView()
        }
        .sheet(isPresented: Binding(get: { mappingProject != nil }, set: { if !$0 { mappingProject = nil } }),
               onDismiss: { Task { await refresh() } }) {
            if let mappingProject {
                if app.projects.contains(where: { $0.id == mappingProject }) {
                    LinkCloudProjectSheet(projectId: mappingProject)
                } else {
                    MemoryFlowcyMappingSheet(projectID: mappingProject, router: router)
                }
            }
        }
        .confirmationDialog("Switch memory databases without copying records?", isPresented: $confirmSwitch) {
            Button("Switch Without Migrating") {
                let scopes = switchScopes
                perform {
                    var failures: [String] = []
                    for scope in scopes {
                        do { try await router.switchWithoutMigrating(scope) }
                        catch { failures.append("\(scopeLabel(scope)): \(error.localizedDescription)") }
                    }
                    feedback = failures.isEmpty ? "Memory database selection updated." : failures.joined(separator: "\n")
                }
            }
        } message: {
            Text("The destination opens with its existing records. Records and retry receipts stay in the previous database.")
        }
        .disabled(working)
        .overlay(alignment: .bottom) {
            if working || feedback != nil {
                HStack {
                    if working { ProgressView().controlSize(.small) }
                    Text(feedback ?? "Checking memory databases…")
                    if !working { Button("Dismiss") { feedback = nil } }
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var databaseOptions: some View {
        ForEach(MemoryDatabase.allCases) { database in Text(database.title).tag(database) }
    }

    private func needsSwitch(_ scope: MemoryDatabaseScope) -> Bool {
        guard let status = statuses[scope] else { return false }
        return status.active != status.requested
    }

    private func scopeRow(_ status: MemoryRouteStatus, showProject: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if showProject { Text(scopeLabel(status.scope)).fontWeight(.medium) }
                let transition = status.active == status.requested ? status.active.title : "\(status.active.title) → \(status.requested.title)"
                Text("\(transition) · \(status.count.map { "\($0) records" } ?? "Unknown count")")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.quaternary.opacity(0.5), in: Capsule())
                Spacer()
                if status.active != status.requested && status.issue == nil {
                    Button(status.job == nil ? "Migrate" : "View Migration") { openMigration([status.scope]) }
                    Button("Switch Without Migrating") { requestSwitch([status.scope]) }
                }
            }
            if let issue = status.issue {
                HStack {
                    Text(issue).foregroundStyle(.secondary)
                    if status.requested == .flowcy, !app.rxAuth.isAuthenticated {
                        Button("Sign in to Flowcy") { showSignIn = true }
                    } else if status.requested == .flowcy, app.sessionProject(id: status.scope.project)?.cloudId == nil {
                        Button("Link to Flowcy Project") { mappingProject = status.scope.project }
                    }
                    Button("Retry") { perform { try await router.retry(status.scope) } }
                }
            }
        }
        .font(.callout)
    }

    private func scopeLabel(_ scope: MemoryDatabaseScope) -> String {
        app.sessionProject(id: scope.project)?.name ?? "Previous Project"
    }

    private func requestSwitch(_ scopes: [MemoryDatabaseScope]) {
        switchScopes = scopes
        confirmSwitch = true
    }

    private func openMigration(_ scopes: [MemoryDatabaseScope]) {
        selection = .init(scopes: scopes)
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        working = true
        feedback = nil
        Task {
            do { try await operation() } catch { feedback = error.localizedDescription }
            await refresh()
            working = false
        }
    }

    private func refresh() async {
        do {
            let choices = try await router.choices()
            savedDefault = choices.global
            selectedDefault = choices.global
            overrides = choices.overrides
            let known = try await router.knownScopes()
            let runtimes = AgentProvider.allCases.filter { $0 != .acp }.map { ("runtime:\($0.rawValue)", $0.displayNameText) }
            let acp = app.acpClients.map { ("acp:\($0.id)", $0.displayName) }
            let personal = app.agentProfiles.map { ("profile:\($0.id.uuidString.lowercased())", $0.displayName) }
            var scopesByAgent = Dictionary(grouping: known, by: \.agent).mapValues(Set.init)
            let projects = app.projects.filter { !$0.isGlobalChat }
            let projectIDs = Set(projects.map(\.id))
            func include(_ project: UUID, _ provider: AgentProvider, _ model: String?) {
                let agent: String
                if provider == .acp {
                    guard let client = app.acpSelectionParts(for: model)?.clientId else { return }
                    agent = "acp:\(client)"
                } else {
                    agent = "runtime:\(provider.rawValue)"
                }
                scopesByAgent[agent, default: []].insert(.init(project: project, agent: agent))
            }
            for project in projects {
                if let provider = project.lastAgentProvider { include(project.id, provider, project.lastModel) }
            }
            for thread in app.allSessionSummaries where projectIDs.contains(thread.projectId) {
                include(thread.projectId, thread.agentProvider, thread.model)
            }
            for profile in app.agentProfiles {
                let agent = "profile:\(profile.id.uuidString.lowercased())"
                scopesByAgent[agent, default: []].insert(.init(project: profile.id, agent: agent))
            }
            agents = (runtimes + acp + personal).map { id, name in
                let scopes = scopesByAgent[id, default: []].sorted { scopeLabel($0) < scopeLabel($1) }
                return AgentRow(id: id, name: name, scopes: scopes)
            }
            var values: [MemoryDatabaseScope: MemoryRouteStatus] = [:]
            for scope in agents.flatMap(\.scopes) { values[scope] = try await router.status(scope) }
            statuses = values
        } catch { feedback = error.localizedDescription }
    }
}

private struct AgentMemoryMigrationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let scopes: [MemoryDatabaseScope]
    let router: MemoryDatabaseRouter
    let label: (MemoryDatabaseScope) -> String
    @State private var jobs: [MemoryDatabaseScope: MemoryMigrationJob] = [:]
    @State private var errors: [MemoryDatabaseScope: String] = [:]
    @State private var active: Set<MemoryDatabaseScope> = []
    @State private var conflict: MemoryMigrationJob?

    var body: some View {
        NavigationStack {
            List(scopes, id: \.self) { scope in
                VStack(alignment: .leading, spacing: 8) {
                    Text(label(scope)).font(.headline)
                    if let job = jobs[scope] { Text("\(job.source.title) → \(job.destination.title)").font(.caption) }
                    if let job = jobs[scope] {
                        Text(status(job)).foregroundStyle(.secondary)
                        if job.phase == .copying {
                            ProgressView(value: Double(job.copied), total: Double(max(job.total, 1)))
                        } else if job.phase == .conflict {
                            Button("Resolve Conflict…") { conflict = job }
                        }
                    } else {
                        Text(errors[scope] ?? "Pending").foregroundStyle(.secondary)
                    }
                    if !active.contains(scope), jobs[scope]?.phase != .migrated {
                        HStack {
                            Button(jobs[scope] == nil ? "Migrate & Switch" : "Resume Migration") { start(scope) }
                            if jobs[scope] != nil {
                                Button("Cancel Switch") { cancel(scope) }
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Text("The previous database stays active until verification finishes.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                .padding()
                .background(.bar)
            }
            .navigationTitle("Memory Database Migration")
        }
        .frame(minWidth: 620, minHeight: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            for scope in scopes {
                jobs[scope] = try? await router.migration(scope)
                if jobs[scope] == nil { start(scope) }
            }
            while !Task.isCancelled {
                for scope in scopes { jobs[scope] = try? await router.migration(scope) }
                if conflict == nil, let item = jobs.values.first(where: { $0.phase == .conflict && active.contains($0.scope) }), !Task.isCancelled {
                    conflict = item
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .confirmationDialog("Destination Records Conflict", isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } }), presenting: conflict) { job in
            Button("Keep Destination") { start(job.scope, decision: .keepDestination) }
            Button("Overwrite with Source", role: .destructive) { start(job.scope, decision: .overwriteSource) }
            Button("Cancel", role: .cancel) {
                conflict = nil
                cancel(job.scope)
            }
        } message: { job in
            Text(job.conflicts.sorted(by: { $0.key < $1.key }).map { "\($0.key) · \($0.value) records" }.joined(separator: "\n"))
        }
        .toolbar {
            if scopes.count > 1 {
                Button("Migrate All Affected") {
                    for scope in scopes where jobs[scope]?.phase != .migrated && !active.contains(scope) { start(scope) }
                }
                .disabled(!active.isEmpty)
            }
        }
    }

    private func status(_ job: MemoryMigrationJob) -> String {
        switch job.phase {
        case .pending: return "Pending"
        case .copying: return "Copying \(job.copied)/\(job.total)"
        case .migrated: return "Migrated to \(job.destination.title)"
        case .conflict: return "Destination conflict"
        case .interrupted: return "Interrupted · \(job.detail ?? "Resume to continue.")"
        }
    }

    private func start(_ scope: MemoryDatabaseScope, decision: MemoryConflictDecision? = nil) {
        active.insert(scope)
        errors[scope] = nil
        Task {
            do { try await router.migrate(scope, decision: decision) }
            catch { errors[scope] = error.localizedDescription }
            jobs[scope] = try? await router.migration(scope)
            active.remove(scope)
            if let job = jobs[scope], job.phase == .conflict, conflict == nil { conflict = job }
        }
    }

    private func cancel(_ scope: MemoryDatabaseScope) {
        Task {
            do {
                try await router.cancel(scope)
                jobs[scope] = nil
                errors[scope] = "Switch cancelled."
            } catch { errors[scope] = error.localizedDescription }
        }
    }
}

struct AgentMemorySettingsLink: View {
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Agent Memory Database…", systemImage: "externaldrive") {
            navigation.open(.general, section: .memory, using: openSettings)
        }
    }
}

private struct MemoryFlowcyMappingSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    let router: MemoryDatabaseRouter
    @State private var chosenProject: String?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List(app.cloudProjects, selection: $chosenProject) { project in
                Text(project.displayName ?? project.name ?? project.repositoryFullName ?? project.id).tag(project.id)
            }
            .overlay {
                if app.cloudProjects.isEmpty {
                    ContentUnavailableView("No Flowcy Projects", systemImage: "externaldrive.badge.icloud")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Link Agent Memory to Flowcy")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Link Project") {
                        guard let chosenProject else { return }
                        Task {
                            do {
                                try await router.setMappedProject(projectID, to: chosenProject)
                                dismiss()
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(chosenProject == nil)
                }
            }
            .alert("Could Not Link Project", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
        .frame(minWidth: 520, minHeight: 380)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await app.refreshCloudProjects() }
    }
}
