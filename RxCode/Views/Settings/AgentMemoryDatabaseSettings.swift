import RxCodeCore
import SwiftUI

/// One agent from the Agents tab and its single memory store.
private struct AgentMemoryRow: Identifiable {
    let id: String
    let name: String
    let scope: MemoryDatabaseScope

    @MainActor static func all(in app: AppState) -> [AgentMemoryRow] {
        app.agentProfiles.map { profile in
            let scope = MemoryDatabaseScope.profile(profile.id)
            return AgentMemoryRow(id: scope.agent, name: profile.displayName, scope: scope)
        }
    }
}

/// Memory tab card summarizing the agent memory database. Opens the
/// management sheet.
struct AgentMemoryDatabaseSummary: View {
    @Environment(AppState.self) private var app
    @State private var defaultDatabase: MemoryDatabase?
    @State private var records: Int?
    @State private var needsAttention = 0
    @State private var showManager = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Agent Memory Database")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
            Text("NoSQL documents and graph memory for agents in the Agents tab. Each agent keeps one store that it uses in every project.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button { showManager = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: ClaudeTheme.size(17)))
                        .foregroundStyle(ClaudeTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Default: \(defaultDatabase?.title ?? "…")")
                            .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                        Text(detail)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if needsAttention > 0 {
                        Label("\(needsAttention) need attention", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(ClaudeTheme.statusWarning)
                    }
                    Text("Manage")
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
                .font(.system(size: ClaudeTheme.size(11)))
                .padding(12)
                .contentShape(Rectangle())
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings-agent-memory-database")
        }
        .task(id: app.activeWorkspace.id) { await refresh() }
        .sheet(isPresented: $showManager, onDismiss: { Task { await refresh() } }) {
            AgentMemoryDatabaseSheet()
        }
    }

    private var detail: String {
        let agents = app.agentProfiles.count
        let agentText = agents == 1 ? String(localized: "1 agent") : String(localized: "\(agents) agents")
        guard let records else { return agentText }
        return agentText + " · " + (records == 1 ? String(localized: "1 record") : String(localized: "\(records) records"))
    }

    private func refresh() async {
        let router = app.agentMemoryDatabase
        guard let choices = try? await router.choices() else { return }
        defaultDatabase = choices.global
        var total = 0
        var attention = 0
        for row in AgentMemoryRow.all(in: app) {
            guard let status = try? await router.status(row.scope) else { continue }
            total += status.count ?? 0
            if status.issue != nil || status.active != status.requested { attention += 1 }
        }
        records = total
        needsAttention = attention
    }
}

/// Chooses the database each agent's memory lives in and migrates records
/// between databases.
struct AgentMemoryDatabaseSheet: View {
    private struct MigrationSelection: Identifiable {
        let id = UUID()
        let scopes: [MemoryDatabaseScope]
    }

    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var selectedDefault = MemoryDatabase.sqlite
    @State private var savedDefault = MemoryDatabase.sqlite
    @State private var overrides: [String: MemoryDatabase] = [:]
    @State private var statuses: [MemoryDatabaseScope: MemoryRouteStatus] = [:]
    @State private var agents: [AgentMemoryRow] = []
    @State private var loaded = false
    @State private var selection: MigrationSelection?
    @State private var mappingProject: UUID?
    @State private var showSignIn = false
    @State private var working = false
    @State private var feedback: String?
    @State private var confirmSwitch = false
    @State private var switchScopes: [MemoryDatabaseScope] = []
    @State private var impact: [AgentMemoryRow] = []

    private var router: MemoryDatabaseRouter { app.agentMemoryDatabase }

    var body: some View {
        NavigationStack {
            Form {
                defaultSection
                agentsSection
            }
            .formStyle(.grouped)
            .overlay {
                if loaded && agents.isEmpty {
                    ContentUnavailableView("No Agents", systemImage: "person.crop.rectangle.stack",
                        description: Text("Create an agent in the Agents tab to give it a memory database."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background)
                }
            }
            .navigationTitle("Agent Memory Database")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .frame(minWidth: 620, minHeight: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: app.activeWorkspace.id) { await refresh() }
        .onChange(of: app.rxAuth.isAuthenticated) { Task { await refresh() } }
        .sheet(item: $selection, onDismiss: { Task { await refresh() } }) { selection in
            AgentMemoryMigrationSheet(scopes: selection.scopes, router: router) { scope in
                agents.first(where: { $0.id == scope.agent })?.name ?? scope.agent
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
                        catch { failures.append("\(name(of: scope)): \(error.localizedDescription)") }
                    }
                    feedback = failures.isEmpty ? String(localized: "Memory database selection updated.") : failures.joined(separator: "\n")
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
                    Text(feedback ?? String(localized: "Checking memory databases…"))
                    if !working { Button("Dismiss") { feedback = nil } }
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(.bottom, 16)
            }
        }
    }

    private var defaultSection: some View {
        Section {
            Picker("Default Database", selection: $selectedDefault) {
                ForEach(MemoryDatabase.allCases) { database in Text(database.title).tag(database) }
            }
            .onChange(of: selectedDefault) { _, choice in
                guard choice != savedDefault else { return }
                impact = agents.filter { overrides[$0.id] == nil }
                perform { try await router.setDefault(choice, scopes: impact.map(\.scope)) }
            }
            if !impact.isEmpty {
                let pending = impact.map(\.scope).filter(needsSwitch)
                let explicit = agents.filter { overrides[$0.id] != nil }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Affects \(impact.count) agents following the default: \(impact.map(\.name).joined(separator: ", "))")
                    if !explicit.isEmpty {
                        Text("Overrides kept: \(explicit.map { "\($0.name) (\(overrides[$0.id]?.title ?? ""))" }.joined(separator: ", "))")
                            .foregroundStyle(.secondary)
                    }
                    if !pending.isEmpty {
                        HStack {
                            Button("Migrate All Affected (\(pending.count))") { selection = .init(scopes: pending) }
                            Button("Switch Without Migrating") { requestSwitch(pending) }
                        }
                    }
                }
                .font(.callout)
            }
        } footer: {
            Text("Agents that use the default follow this database. Switching never deletes records from the previous database.")
        }
    }

    private var agentsSection: some View {
        Section("Agents") {
            ForEach(agents) { agent in
                agentRow(agent)
            }
        }
    }

    private func agentRow(_ agent: AgentMemoryRow) -> some View {
        let status = statuses[agent.scope]
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.name).fontWeight(.medium)
                    if let status {
                        let transition = status.active == status.requested
                            ? status.active.title : "\(status.active.title) → \(status.requested.title)"
                        Text("\(transition) · \(status.count.map { String(localized: "\($0) records") } ?? String(localized: "Unknown count"))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Picker("Database for \(agent.name)", selection: Binding(
                    get: { overrides[agent.id] }, set: { choice in
                        perform { try await router.setOverride(choice, agent: agent.id, scopes: [agent.scope]) }
                    }
                )) {
                    Text("Use Default").tag(nil as MemoryDatabase?)
                    ForEach(MemoryDatabase.allCases) { database in
                        Text(database.title).tag(Optional(database))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if let status, status.active != status.requested, status.issue == nil {
                HStack {
                    Button(status.job == nil ? "Migrate" : "View Migration") { selection = .init(scopes: [agent.scope]) }
                    Button("Switch Without Migrating") { requestSwitch([agent.scope]) }
                }
            }
            if let status, let issue = status.issue {
                Text(issue).font(.callout).foregroundStyle(.secondary)
                HStack {
                    if status.requested == .flowcy, !app.rxAuth.isAuthenticated {
                        Button("Sign in to Flowcy") { showSignIn = true }
                    } else if status.requested == .flowcy, app.sessionProject(id: agent.scope.project)?.cloudId == nil {
                        Button("Link to Flowcy Project") { mappingProject = agent.scope.project }
                    }
                    Button("Retry") { perform { try await router.retry(agent.scope) } }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func needsSwitch(_ scope: MemoryDatabaseScope) -> Bool {
        guard let status = statuses[scope] else { return false }
        return status.active != status.requested
    }

    private func name(of scope: MemoryDatabaseScope) -> String {
        agents.first(where: { $0.scope == scope })?.name ?? scope.agent
    }

    private func requestSwitch(_ scopes: [MemoryDatabaseScope]) {
        switchScopes = scopes
        confirmSwitch = true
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
            agents = AgentMemoryRow.all(in: app)
            var values: [MemoryDatabaseScope: MemoryRouteStatus] = [:]
            for agent in agents { values[agent.scope] = try await router.status(agent.scope) }
            statuses = values
        } catch { feedback = error.localizedDescription }
        loaded = true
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
            navigation.open(.memory, section: nil, using: openSettings)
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
