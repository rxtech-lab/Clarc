import Foundation
import RxCodeCore

/// A named event RxCode makes available to agents.
struct AgentHookDefinition: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let name: String
        let description: String
    }

    /// Stable across launches; saved subscriptions refer to it.
    let name: String
    let title: String
    let description: String
    /// Everything an event may carry, in the order agents read it.
    let fields: [Field]
    /// What following the hook means, written for the user.
    var summary = ""
    var systemImage = "bell"
}

enum AgentHookError: LocalizedError, Equatable {
    case invalidName
    case conflictingDefinition(String)
    case unknownHook(String)

    var errorDescription: String? {
        switch self {
        case .invalidName: "A hook needs a name."
        case .conflictingDefinition(let name): "The hook \(name) is already registered with a different definition."
        case .unknownHook(let name): "No hook is named \"\(name)\". Call action=list to see the available hooks."
        }
    }
}

/// One occurrence of a hook, waiting for one agent.
struct AgentHookEvent: Sendable {
    /// Identifies the occurrence, so a repeated report of it is ignored.
    let occurrenceID: String
    let registrationID: UUID
    let hook: AgentHookDefinition
    let occurredAt: Date
    var fields: [String: String] = [:]
    /// The project whose access decides who may hear the event.
    var projectID: UUID?
    var threadID: String?
    /// The finished job, for job outcomes. Only its owner may hear them.
    var job: AgentJob?
    /// The subscription that admitted the event. A later subscription to the
    /// same hook has another token and does not revive it.
    var subscriptionToken = UUID()

    /// These events may unblock work or answer a pending user request.
    var isTimeSensitive: Bool {
        let outcome = fields["outcome"] ?? ""
        return job != nil || hook == .jobFinished || hook == .approvalRequested || hook == .questionAsked
            || hook == .ciFailed || (hook == .ciCompleted && AppState.isFailureConclusion(outcome))
            || (hook == .threadCompleted && outcome == "failed")
    }
}

/// Time source of `AgentHookCenter`, replaced by a controlled one in tests.
@MainActor
protocol AgentHookClock: AnyObject {
    var now: Duration { get }
    /// Runs `action` once `now` reaches `deadline`. Returns a cancel handler.
    func schedule(at deadline: Duration, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void
}

@MainActor
final class SystemAgentHookClock: AgentHookClock {
    private let start = ContinuousClock.now

    var now: Duration { ContinuousClock.now - start }

    func schedule(at deadline: Duration, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let instant = start + deadline
        let task = Task { @MainActor in
            do { try await Task.sleep(until: instant, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            action()
        }
        return { task.cancel() }
    }
}

/// The live catalog of hooks agents can follow, and the batches of events
/// waiting for each agent. Separate from `HookManager`, whose built-in actions
/// run in sequence and return results the IDE needs immediately.
///
/// Who follows a hook and where a batch is sent belong to `AppState`; this
/// type only knows registrations, occurrences and deadlines.
@MainActor
final class AgentHookCenter {
    /// Routine activity can accumulate across several separate workspace actions.
    static let quietPeriod: Duration = .seconds(15)
    static let maximumDelay: Duration = .seconds(60)
    private static let promptQuietPeriod: Duration = .seconds(1)
    private static let promptMaximumDelay: Duration = .seconds(5)
    /// Occurrence ids remembered per registration.
    private static let occurrenceLimit = 2048

    private struct Registration {
        let id: UUID
        let definition: AgentHookDefinition
        var seen: Set<String> = []
        var seenOrder: [String] = []
    }

    private struct Batch {
        var events: [AgentHookEvent]
        /// Starts with the first event and can only move earlier.
        var limit: Duration
        var quietPeriod: Duration
        var cancelTimer: @MainActor () -> Void
    }

    private let clock: any AgentHookClock
    private var registrations: [Registration] = []
    private var batches: [UUID: Batch] = [:]
    /// Called with an agent's events, in occurrence order, once its batch is ready.
    /// Native listeners receive an admitted occurrence immediately, even without a following agent.
    /// The full reply is available during this callback only.
    var onOccurrence: ((AgentHookEvent, SessionEndPayload?) -> Void)?
    var onBatchReady: (UUID, [AgentHookEvent]) -> Void = { _, _ in }

    init(clock: (any AgentHookClock)? = nil) {
        self.clock = clock ?? SystemAgentHookClock()
    }

    // MARK: Catalog

    var definitions: [AgentHookDefinition] { registrations.map(\.definition) }

    /// Makes a hook discoverable. Repeating an identical active registration
    /// returns its current id.
    func register(_ definition: AgentHookDefinition) throws -> UUID {
        guard !definition.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentHookError.invalidName }
        if let active = registrations.first(where: { $0.definition.name == definition.name }) {
            guard active.definition == definition else { throw AgentHookError.conflictingDefinition(definition.name) }
            return active.id
        }
        let registration = Registration(id: UUID(), definition: definition)
        registrations.append(registration)
        return registration.id
    }

    /// Retires `id`. Returns the withdrawn definition, or `nil` when `id` is
    /// not active.
    func retire(_ id: UUID) -> AgentHookDefinition? {
        guard let index = registrations.firstIndex(where: { $0.id == id }) else { return nil }
        return registrations.remove(at: index).definition
    }

    func registrationID(named name: String) -> UUID? {
        registrations.first { $0.definition.name == name }?.id
    }

    func definition(for id: UUID) -> AgentHookDefinition? {
        registrations.first { $0.id == id }?.definition
    }

    /// Records an occurrence. `false` when the registration is retired or the
    /// occurrence was already reported.
    func admit(occurrence: String, registrationID: UUID) -> Bool {
        guard let index = registrations.firstIndex(where: { $0.id == registrationID }),
              registrations[index].seen.insert(occurrence).inserted else { return false }
        registrations[index].seenOrder.append(occurrence)
        if registrations[index].seenOrder.count > Self.occurrenceLimit {
            registrations[index].seen.remove(registrations[index].seenOrder.removeFirst())
        }
        return true
    }

    // MARK: Batches

    func enqueue(_ event: AgentHookEvent, for agentID: UUID) {
        let now = clock.now
        var batch = batches[agentID] ?? Batch(
            events: [], limit: now + Self.maximumDelay, quietPeriod: Self.quietPeriod, cancelTimer: {}
        )
        if event.isTimeSensitive {
            batch.limit = min(batch.limit, now + Self.promptMaximumDelay)
            batch.quietPeriod = Self.promptQuietPeriod
        }
        batch.cancelTimer()
        batch.events.append(event)
        batch.cancelTimer = clock.schedule(at: min(now + batch.quietPeriod, batch.limit)) { [weak self] in
            self?.flush(agentID)
        }
        batches[agentID] = batch
    }

    func waitingEvents(for agentID: UUID) -> [AgentHookEvent] {
        batches[agentID]?.events ?? []
    }

    /// Drops one registration's waiting events, for one agent or for all.
    /// Other events keep their deadline; a batch left empty loses its timer.
    func removeEvents(of registrationID: UUID, for agentID: UUID? = nil) -> [AgentHookEvent] {
        var removed: [AgentHookEvent] = []
        for id in agentID.map({ [$0] }) ?? Array(batches.keys) {
            guard var batch = batches[id] else { continue }
            removed += batch.events.filter { $0.registrationID == registrationID }
            batch.events.removeAll { $0.registrationID == registrationID }
            if batch.events.isEmpty {
                batch.cancelTimer()
                batches[id] = nil
            } else {
                batches[id] = batch
            }
        }
        return removed
    }

    /// Drops everything waiting for a deleted agent.
    func discardBatch(for agentID: UUID) {
        batches.removeValue(forKey: agentID)?.cancelTimer()
    }

    private func flush(_ agentID: UUID) {
        guard let batch = batches.removeValue(forKey: agentID) else { return }
        batch.cancelTimer()
        onBatchReady(agentID, batch.events)
    }
}

// MARK: - Built-in hooks

extension AgentHookDefinition {
    private static let project = [
        Field(name: "project_id", description: "Project the event happened in."),
        Field(name: "project_name", description: "Name of that project."),
    ]
    private static let thread = [
        Field(name: "thread_id", description: "The affected chat thread."),
        Field(name: "title", description: "The thread's title."),
    ] + project

    static let taskCompleted = AgentHookDefinition(
        name: "task_board.item_completed",
        title: "Task-board item completed",
        description: "An existing item on a project's task board moved into Done. Reopening and completing it again is a new event.",
        fields: [
            Field(name: "task_id", description: "The completed task."),
            Field(name: "title", description: "The task's title."),
            Field(name: "previous_status", description: "Column the task came from."),
            Field(name: "status", description: "Done column the task is in now."),
        ] + project,
        summary: String(localized: "A task on any project's board moves to Done."),
        systemImage: "checkmark.circle"
    )

    static let jobFinished = AgentHookDefinition(
        name: "background_job.finished",
        title: "Background job finished",
        description: "One of your own background jobs (subagent, shell command, scheduled run or teammate request) succeeded, failed or was cancelled. Replaces the ordinary report of that job and adds cancellations, which are otherwise silent.",
        fields: [
            Field(name: "job_id", description: "The finished job."),
            Field(name: "status", description: "succeeded, failed or cancelled."),
            Field(name: "report", description: "The job's title, thread, exit code, error and result, as recorded."),
        ],
        summary: String(localized: "One of this agent's own jobs succeeds, fails or is cancelled. When off, the agent still hears about successes and failures, but not cancellations."),
        systemImage: "gearshape.2"
    )

    static let threadStopped = AgentHookDefinition(
        name: "thread.stopped",
        title: "Thread stopped",
        description: "A chat thread's running turn was interrupted before it finished. A reply that completes normally is not reported.",
        fields: thread,
        summary: String(localized: "A reply is interrupted before it finishes."),
        systemImage: "stop.circle"
    )

    static let threadCreated = AgentHookDefinition(
        name: "thread.created",
        title: "New thread created",
        description: "A new chat thread was created. Reopening a thread or sending another message in it is not reported.",
        fields: thread,
        summary: String(localized: "A new chat thread starts in any project."),
        systemImage: "plus.bubble"
    )

    static let approvalRequested = AgentHookDefinition(name: "thread.approval_requested", title: "Approval requested",
        description: "A thread needs permission to run a tool.",
        fields: thread + [Field(name: "tool", description: "Tool that needs permission.")])
    static let questionAsked = AgentHookDefinition(name: "thread.question_asked", title: "Question asked",
        description: "A thread is waiting for an answer.", fields: thread)

    static let threadCompleted = AgentHookDefinition(
        name: "thread.completed", title: "Thread completed",
        description: "A thread finished its reply or reported an error.",
        fields: thread + [Field(name: "outcome", description: "passed or failed")],
        summary: String(localized: "A project thread finishes its last queued reply or reports an error."),
        systemImage: "checkmark.bubble"
    )

    private static let branchFields = project + [
        Field(name: "repository", description: "GitHub owner and repository."),
        Field(name: "branch", description: "Tracked branch."),
        Field(name: "head_sha", description: "Commit reported by CI."),
        Field(name: "pr_number", description: "Associated pull request number."),
        Field(name: "url", description: "Workflow run or pull request link."),
    ]
    private static let ciFields = branchFields + [
        Field(name: "workflow", description: "Workflow name when available."),
        Field(name: "outcome", description: "Workflow conclusion."),
    ]
    static let ciCompleted = AgentHookDefinition(name: "ci.completed", title: "CI completed",
        description: "A monitored workflow reached a terminal conclusion.", fields: ciFields)
    static let ciFailed = AgentHookDefinition(name: "ci.failed", title: "CI failed",
        description: "A monitored workflow failed.", fields: ciFields, systemImage: "xmark.circle")
    static let ciPassed = AgentHookDefinition(name: "ci.passed", title: "CI passed",
        description: "A monitored workflow passed.", fields: ciFields, systemImage: "checkmark.circle")
    static let branchMerged = AgentHookDefinition(name: "branch.merged", title: "Branch merged",
        description: "A tracked branch's pull request was merged.", fields: branchFields)

    static let builtIn = [taskCompleted, jobFinished, threadStopped, threadCreated, threadCompleted,
                          ciCompleted, ciFailed, ciPassed, branchMerged, approvalRequested, questionAsked]
}
