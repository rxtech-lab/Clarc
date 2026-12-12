import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct BenchmarkSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let source: ChatCreationSource
    @State private var prompt: String
    @State private var team: [BenchmarkParticipant] = []
    @State private var search = ""
    @Environment(WindowState.self) private var window
    @State private var selectedProjectID: UUID?
    @State private var starting = false
    @State private var error: String?

    init(source: ChatCreationSource, goal: String) {
        self.source = source
        let draft = [source.transcript, goal].filter { !$0.isEmpty }.joined(separator: "\n\n")
        _prompt = State(initialValue: MarkdownDescriptionEditor.markdown(forChatDraft: draft, files: source.draftFiles))
    }

    private var project: Project? {
        guard source.project.isGlobalChat else { return source.project }
        return app.projects.first { $0.id == selectedProjectID } ?? app.projects.first
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                setup
                Divider()
                picker.frame(minWidth: 280, idealWidth: 310, maxWidth: 370)
            }
            .navigationTitle("Benchmark Mode")
            .navigationSubtitle(source.worktreeBranch ?? project?.name ?? "")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Run Benchmark") { start() }
                        .disabled(project == nil || team.count < 2 || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("benchmark-run")
                }
            }
        }
        .frame(minWidth: 740, idealWidth: 880, maxWidth: .infinity, minHeight: 530, idealHeight: 600, maxHeight: .infinity)
        .interactiveDismissDisabled(starting)
        .disabled(starting)
        .onAppear {
            if let current = app.benchmarkGroups.flatMap(\.members).first(where: { $0.id == source.model.key }) {
                team = [current]
            }
        }
        .overlay { if starting { PlanningProgress(label: "Preparing worktrees…") } }
        .planningError($error)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 16) {
            if source.project.isGlobalChat {
                if let project {
                    Picker("Git project", selection: Binding(get: { project.id }, set: { selectedProjectID = $0 })) {
                        ForEach(app.projects) { Text($0.name).tag($0.id) }
                    }
                } else {
                    Text("Add a Git project to your workspace to run a benchmark.")
                }
            }
            MarkdownDescriptionEditor(text: $prompt, placeholder: String(localized: "What should every agent answer?"),
                                      title: "Shared prompt", height: 150, identifierPrefix: "benchmark-prompt",
                                      editorIdentifier: "benchmark-prompt")
            HStack {
                Text("Team").font(.headline)
                Text(team.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if team.count < 2 {
                    Text("Select at least two agents").font(.callout).foregroundStyle(.secondary)
                }
            }
            if team.isEmpty {
                ContentUnavailableView("Choose Your Team", systemImage: "person.2")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(team) { participant in
                            HStack {
                                BenchmarkIdentity(participant: participant)
                                Spacer()
                                Button("Remove \(participant.name)", systemImage: "minus.circle") {
                                    team.removeAll { $0.id == participant.id }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }.padding(.trailing, 6)
                }
            }
            Text("One benchmark keeps all agent histories together. Each agent gets a separate Git worktree from the same commit. Uncommitted changes stay here. Saved agents keep their profile instructions.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var picker: some View {
        let groups = app.benchmarkGroups
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = groups.map { group in
            group.members.filter { query.isEmpty || "\($0.name) \($0.detail)".localizedCaseInsensitiveContains(query) }
        }
        return VStack(spacing: 0) {
            TextField("Search agents and models", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("benchmark-search")
                .padding(14)
            if matches.allSatisfy(\.isEmpty) {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(groups.indices, id: \.self) { index in
                        if !matches[index].isEmpty {
                            Section(groups[index].title) {
                                ForEach(matches[index]) { member in
                                    Toggle(isOn: Binding(get: { team.contains { $0.id == member.id } }, set: { selected in
                                        team.removeAll { $0.id == member.id }
                                        if selected { team.append(member) }
                                    })) {
                                        if member.profile != nil {
                                            BenchmarkIdentity(participant: member)
                                        } else {
                                            Text(member.name)
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                    .accessibilityIdentifier("benchmark-choice-\(member.id)")
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func start() {
        guard !starting, let project, let run = AgentBenchmark(prompt: prompt, team: team) else { return }
        starting = true
        Task {
            defer { starting = false }
            do {
                try await app.startBenchmark(run, project: project, sourcePath: source.worktreePath, in: window)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct BenchmarkIdentity: View {
    let participant: BenchmarkParticipant

    var body: some View {
        HStack(spacing: 9) {
            if let profile = participant.profile {
                AgentAvatarView(agent: profile, size: 32, animated: false, showsStatus: false)
            } else {
                Image(systemName: "cpu")
                    .foregroundStyle(ClaudeTheme.accent)
                    .frame(width: 32, height: 32)
                    .background(ClaudeTheme.accentSubtle, in: Circle())
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(participant.name).fontWeight(.medium)
                Text(participant.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
