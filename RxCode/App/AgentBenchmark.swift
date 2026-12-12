import Foundation
import SwiftData
import RxCodeCore

struct BenchmarkParticipant: Identifiable {
    let model: AgentModel
    let providerName: String
    var profile: AgentProfile?
    var effort: String?

    var id: String { profile?.id.uuidString ?? model.key }
    var name: String { profile?.displayName ?? model.displayName }
    var detail: String { profile == nil ? providerName : "\(providerName) · \(model.displayName)" }

    // Include only the saved persona. Conversation history, memories and
    // helper instructions do not belong in a standalone comparison.
    func request(for prompt: String) -> String {
        guard let profile else { return prompt }
        return ["You are \(profile.displayName).", profile.tone.promptDescription,
                profile.personality, profile.instructions, "User prompt\n\(prompt)"]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

extension AppState {
    var benchmarkGroups: [(title: String, members: [BenchmarkParticipant])] {
        var groups = codingModelSections.map { section in
            (title: section.title, members: section.models.map {
                BenchmarkParticipant(model: $0, providerName: section.title)
            })
        }
        let models = groups.flatMap(\.members)
        let saved = agentProfiles.compactMap { profile -> BenchmarkParticipant? in
            let config = resolvedAgentConfig(profile)
            guard var member = models.first(where: { $0.model.provider == config.provider && $0.model.id == config.model }) else { return nil }
            member.profile = profile
            member.effort = config.effort
            return member
        }
        if !saved.isEmpty { groups.insert(("My Agents", saved), at: 0) }
        return groups
    }
}

struct AgentBenchmark {
    let id = UUID()
    let prompt: String
    let team: [BenchmarkParticipant]

    init?(prompt: String, team: [BenchmarkParticipant]) {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              team.count >= 2, Set(team.map(\.id)).count == team.count else { return nil }
        self.prompt = prompt
        self.team = team
    }

    struct Checkout {
        let participant: BenchmarkParticipant
        let branch: String
        let path: String
    }

    /// Pin once, even when the source is itself a linked checkout. Never reuse
    /// an existing branch or let a participant fall back to the source folder.
    func prepare(at source: String) async throws -> (base: String, checkouts: [Checkout]) {
        guard let root = try await GitHelper.workingTreeRoot(at: source),
              let base = await GitHelper.headCommit(at: root), !base.isEmpty else {
            throw PlanningTurnError(message: "Choose a Git project with at least one commit to run a benchmark.")
        }
        let key = id.uuidString.lowercased()
        let directory = AppSupport.bundleScopedURL.appendingPathComponent("worktrees/benchmark/\(key)")
        var checkouts: [Checkout] = []
        do {
            for (index, participant) in team.enumerated() {
                try Task.checkCancellation()
                let branch = "benchmark/\(key.prefix(12))/agent-\(index + 1)"
                let path = directory.appendingPathComponent("agent-\(index + 1)").path
                _ = try await GitHelper.readOutput(["worktree", "add", "-b", branch, "--", path, base], at: root)
                checkouts.append(Checkout(participant: participant, branch: branch, path: path))
            }
            try Task.checkCancellation()
            return (base, checkouts)
        } catch {
            // Roll back only clean, unused checkouts and unchanged branch tips.
            // A cancelled setup must still be able to run its cleanup commands.
            let created = checkouts
            await Task.detached {
                for item in created {
                    if await GitHelper.runWithError(["worktree", "remove", "--", item.path], at: root) == nil {
                        _ = await GitHelper.runWithError(["update-ref", "-d", "refs/heads/\(item.branch)", base], at: root)
                    }
                }
            }.value
            throw error
        }
    }
}

struct BenchmarkLink {
    let id: UUID
    let baseCommit: String
    let name: String
}

extension AppState {
    @discardableResult
    func startBenchmark(_ run: AgentBenchmark, project: Project, sourcePath: String?, in window: WindowState) async throws -> [String] {
        let prepared = try await run.prepare(at: sourcePath ?? project.path)
        var ids: [String] = []
        // sendPrompt starts a background stream and returns before its reply.
        // Each window holds its own model selection, cwd and pending session ID.
        for item in prepared.checkouts {
            let participant = item.participant
            let chat = WindowState()
            chat.selectedProject = project
            chat.sessionAgentProvider = participant.model.provider
            chat.sessionModel = participant.model.id
            chat.sessionEffort = participant.effort
            chat.sessionPermissionMode = window.sessionPermissionMode ?? permissionMode
            chat.pendingWorktreeBranch = item.branch
            chat.pendingWorktreePath = item.path
            let link = BenchmarkLink(id: run.id, baseCommit: prepared.base, name: participant.name)
            await sendPrompt(participant.request(for: run.prompt), displayText: run.prompt, benchmark: link, in: chat)
            if let id = chat.currentSessionId { ids.append(id) }
        }
        guard let first = ids.first else { throw PlanningTurnError(message: "Could not open the benchmark chats.") }
        selectSession(id: first, inAgents: window.showsWorkspaceConversation, in: window)
        return ids.map { resolveCurrentSessionId($0) }
    }
}

extension ThreadStore {
    func benchmarkThreads(_ id: UUID) -> [ChatSession.Summary] {
        let descriptor = FetchDescriptor<ChatThread>(
            predicate: #Predicate { $0.benchmarkID == id },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        return (try? context.fetch(descriptor))?.map { $0.toSummary() } ?? []
    }
}

extension AgentBenchmark {
    /// Include committed and uncommitted changes, plus files Git has not yet indexed.
    @concurrent static func changeSummary(at path: String, from base: String) async throws -> String {
        async let tracked = GitHelper.readOutput(
            ["diff", "--stat", "--stat-width=48", "--no-ext-diff", "--no-textconv", base, "--"], at: path, timeout: 15)
        async let added = GitHelper.readOutput(["ls-files", "--others", "--exclude-standard", "-z"], at: path, timeout: 15)
        let newFiles = try await added.split(separator: "\0").map { "+ \($0)" }
        let summary = try await ([tracked] + newFiles).filter { !$0.isEmpty }.joined(separator: "\n")
        return summary.isEmpty ? String(localized: "No changes since the starting commit") : summary
    }
}

extension Array where Element == ChatSession.Summary {
    /// Keep the first participant as the stable sidebar destination. Activity on
    /// any participant moves that same row up the list.
    func groupingBenchmarks() -> Self {
        guard contains(where: { $0.benchmarkID != nil }) else { return self }
        var result: Self = []
        var indices: [UUID: Int] = [:]
        for chat in self {
            guard let group = chat.benchmarkID else {
                result.append(chat)
                continue
            }
            guard let index = indices[group] else {
                indices[group] = result.count
                result.append(chat)
                continue
            }
            let previous = result[index]
            let first = (chat.createdAt, chat.id) < (previous.createdAt, previous.id) ? chat : previous
            result[index] = first
            result[index].updatedAt = Swift.max(previous.updatedAt, chat.updatedAt)
        }
        return result
    }
}

extension AppState {
    func historyRowID(for id: String?) -> String? {
        guard let id, let group = allSessionSummaries.first(where: { $0.id == id })?.benchmarkID else { return id }
        return allSessionSummaries.filter { $0.benchmarkID == group }.groupingBenchmarks().first?.id ?? id
    }

    func historyStatus(for summary: ChatSession.Summary, in window: WindowState) -> ChatStatus {
        guard let group = summary.benchmarkID else { return chatStatus(forSessionId: summary.id, in: window) }
        let statuses = allSessionSummaries.filter { $0.benchmarkID == group }.map { chatStatus(forSessionId: $0.id, in: window) }
        if statuses.contains(.awaitingPermission) { return .awaitingPermission }
        if statuses.contains(.streaming) { return .streaming }
        return statuses.contains(.done) ? .done : .idle
    }

    func historyMembers(of session: ChatSession) -> [ChatSession] {
        guard let group = session.benchmarkID else { return [session] }
        let members = threadStore.benchmarkThreads(group).map { $0.makeSession() }
        return members.isEmpty ? [session] : members
    }
}
