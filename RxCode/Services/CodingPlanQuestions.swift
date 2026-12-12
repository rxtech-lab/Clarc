import Foundation
import RxCodeCore

/// Keep the per-turn bridge, provider allowlists and local tools in sync.
nonisolated enum DebateTools {
    static let explanation = IDETool(
        name: JSONUITool.ideName,
        description: """
        Explain a plan or review inline in the debate and any resulting plan version with a short title, plain-text summary and JSON UI spec.
        Use {root, elements} where elements maps unique IDs to {type, props, children?}. Children are IDs.
        Prefer Tabs {tabs: [labels]} with one child per label, Disclosure {title, expanded?} for details,
        Steps {items: [{title, detail?}]} for a sequence, Stack for groups, Text {text} for Markdown,
        List {items: [strings]} for checks and Callout {title?, text, tone?} for risks.
        Interactions are local. Ask for decisions through ide__ask_user. Finish the requested written response too.
        """,
        visibility: .alwaysIDEOnly,
        inputSchema: {
            var schema = JSONUITool.inputSchema.objectValue ?? [:]
            var properties = schema["properties"]?.objectValue ?? [:]
            properties["presentation"] = ["type": "string", "enum": ["inline"]]
            schema["properties"] = .object(properties)
            return .object(schema)
        }()
    )
    static let presentations = [IDEToolRegistry.createPlanStoryboard, explanation]
    static let all = [IDEToolRegistry.askUser] + presentations
    static let names = all.map(\.name)
}

/// One speaker's debate tools. Its calls belong to the plan thread even though
/// every backend turn has a fresh session key.
@MainActor
final class CodingPlanQuestions: IDEToolHandling {
    private static let idPrefix = "coding-plan-question-"
    private weak var appState: AppState?
    private weak var room: CodingPlanRoom?
    private let runID: UUID
    private var pending: [String: Task<IDEUserQuestion.Response, Error>] = [:]
    private var lastResolvedAt: ContinuousClock.Instant?
    private var closed = false
    private(set) var storyboardPrompts: [String]?

    init(appState: AppState, room: CodingPlanRoom, runID: UUID) {
        self.appState = appState
        self.room = room
        self.runID = runID
    }

    static func owns(_ toolUseID: String) -> Bool { toolUseID.hasPrefix(idPrefix) }
    func isPending(_ toolUseID: String) -> Bool { pending[toolUseID] != nil }

    func ideAvailableTools(forSession sessionKey: String) async -> [IDETool] { DebateTools.all }

    // Some providers only stream an MCP wrapper or omit the arguments. Keep the
    // validated calls as the source of the cards for both live and saved turns.
    private var explanations: [ToolCall] = []

    func includingExplanations(_ turn: PlanningTurn) -> PlanningTurn {
        guard !explanations.isEmpty else { return turn }
        var turn = turn
        turn.toolCalls.removeAll { JSONUITool.matches($0) }
        turn.toolCalls += explanations
        return turn
    }

    func ideHandleToolCall(name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        if name == DebateTools.explanation.name {
            guard !closed, let room, room.runID == runID, room.plan.approvedVersionID == nil else { throw CancellationError() }
            do {
                let view = try JSONUITool.validated(arguments)
                guard view.payload.presentation == .inline else {
                    throw IDEToolError.invalidArguments("Debate explanations use inline presentation.")
                }
                let result = "Explanation added to the debate. Continue with the requested Markdown, including the full plan when drafting or revising."
                explanations.append(ToolCall(id: UUID().uuidString, name: name, input: arguments.objectValue ?? [:], result: result))
                room.liveTurn = includingExplanations(room.liveTurn)
                return .string(result)
            } catch let error as JSONUIToolError {
                throw IDEToolError.invalidArguments(error.localizedDescription)
            }
        }
        if name == IDEToolRegistry.createPlanStoryboard.name {
            guard !closed, let room, room.runID == runID, room.plan.approvedVersionID == nil else { throw CancellationError() }
            if let fields = arguments.objectValue, fields.isEmpty {
                storyboardPrompts = []
                return .string("Storyboard queued. RxCode will plan and draw four scenes when this turn finishes.")
            }
            guard let values = arguments["scenes"]?.arrayValue, values.count == 4 else {
                throw IDEToolError.invalidArguments("Supply four scenes in reading order.")
            }
            storyboardPrompts = try values.map { item in
                guard let text = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { throw IDEToolError.invalidArguments("Each scene needs a visual description.") }
                return text
            }
            return .string("Four scenes queued. Finish this debate turn to render them in the plan.")
        }
        guard name == IDEToolRegistry.askUser.name else { throw IDEToolError.unknownTool(name) }
        return .string(try await ask(arguments))
    }

    var storyboardOnlyReply: String? {
        guard storyboardPrompts != nil, let room else { return nil }
        if room.plan.nextStep?.writesPlan == true { return room.plan.versions.last?.markdown }
        return "The storyboard is queued for rendering."
    }

    func ask(_ arguments: JSONValue) async throws -> String {
        let question = try IDEUserQuestion(arguments)
        guard !closed, let room, room.runID == runID, let appState else { throw CancellationError() }
        let id = Self.idPrefix + UUID().uuidString
        let response = Task {
            defer {
                pending.removeValue(forKey: id)
                lastResolvedAt = .now
                if appState.mobilePendingRequests[id] != nil { appState.clearAutoResolvedPermissions([id]) }
            }
            let response = await question.ask(via: appState.permission, sessionID: room.plan.id.uuidString, toolUseID: id)
            try Task.checkCancellation()
            guard room.runID == runID, !closed else { throw CancellationError() }
            if let answer = response.answer {
                var updated = room.plan
                updated.contributions.append(.init(role: "You", model: nil, text: answer, question: question.question))
                try appState.threadStore.saveCodingPlan(updated)
                room.plan = updated
            }
            return response
        }
        pending[id] = response
        return try await withTaskCancellationHandler {
            try await response.value.result
        } onCancel: {
            response.cancel()
        }
    }

    func inactivityDeadline(streamDeadline: ContinuousClock.Instant, timeout: Duration) -> ContinuousClock.Instant {
        if !pending.isEmpty { return .now.advanced(by: timeout) }
        return max(streamDeadline, lastResolvedAt?.advanced(by: timeout) ?? streamDeadline)
    }

    /// Some external clients finish after their own MCP timeout. If an answer
    /// arrives after that, retry this speaker with the saved clarification.
    func receivedAnswerAfterTurn() async throws -> Bool {
        let outstanding = Array(pending.values)
        var answered = false
        for task in outstanding {
            if try await task.value.answer != nil { answered = true }
        }
        return answered
    }

    func close() {
        closed = true
        let ids = Array(pending.keys)
        for task in pending.values { task.cancel() }
        pending.removeAll()
        appState?.clearAutoResolvedPermissions(ids)
    }
}
