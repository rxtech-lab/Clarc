import Foundation
import RxCodeCore
import os

extension CodexAppServer {
    nonisolated func initializeParams() -> [String: JSONValue] {
        [
            "clientInfo": .object([
                "name": .string("RxCode"),
                "title": .string("RxCode"),
                "version": .string(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
            ]),
            "capabilities": .object([:])
        ]
    }

    nonisolated func threadParams(threadId: String?, cwd: String) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["cwd": .string(cwd)]
        if let threadId { params["threadId"] = .string(threadId) }
        return params
    }

    nonisolated func threadStartParams(threadId: String?, cwd: String, permissionMode: PermissionMode, planMode: Bool, ideInstructions: String?, isEphemeral: Bool = false) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["cwd": .string(cwd)]
        if let threadId { params["threadId"] = .string(threadId) }
        params["approvalPolicy"] = .string(Self.codexApprovalPolicy(permissionMode: permissionMode, planMode: planMode))
        params["sandbox"] = .string(Self.codexSandboxMode(permissionMode: permissionMode, planMode: planMode))
        params["approvalsReviewer"] = .string(Self.codexApprovalsReviewer(permissionMode: permissionMode, planMode: planMode))
        if isEphemeral {
            params["ephemeral"] = .bool(true)
            params["approvalPolicy"] = .string("never")
        }
        var instructions: [String] = []
        if let ideInstructions, !ideInstructions.isEmpty { instructions.append(ideInstructions) }
        if planMode && !isEphemeral { instructions.append(Self.planModeInstructions) }
        if !instructions.isEmpty {
            params["developerInstructions"] = .string(instructions.joined(separator: "\n\n"))
        }
        return params
    }

    nonisolated func turnParams(threadId: String, prompt: String, cwd: String, model: String?, permissionMode: PermissionMode, planMode: Bool) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "threadId": .string(threadId),
            "cwd": .string(cwd),
            "input": .array([
                .object(["type": .string("text"), "text": .string(prompt)])
            ])
        ]
        if let model { params["model"] = .string(model) }
        params["approvalPolicy"] = .string(Self.codexApprovalPolicy(permissionMode: permissionMode, planMode: planMode))
        params["sandboxPolicy"] = Self.codexSandboxPolicy(permissionMode: permissionMode, planMode: planMode)
        params["approvalsReviewer"] = .string(Self.codexApprovalsReviewer(permissionMode: permissionMode, planMode: planMode))
        return params
    }

    /// Thread overrides replace the MCP table, so even disabled servers need their transport.
    static func mainAgentThreadConfig(from config: JSONValue?) -> [String: JSONValue]? {
        guard let effective = config?["mcp_servers"]?.objectValue,
              effective["rxcode-ide"]?["command"]?.stringValue != nil else { return nil }
        var servers: [String: JSONValue] = [:]
        for (name, value) in effective {
            guard let entry = value.objectValue else { return nil }
            // config/read returns unset options such as tool_timeout_sec as null.
            // Omit them when Codex converts this request back into TOML.
            var fields = entry.filter { !$0.value.isNull }
            if name != "rxcode-ide" { fields["enabled"] = .bool(false) }
            servers[name] = .object(fields)
        }
        var overrides: [String: JSONValue] = ["mcp_servers": .object(servers)]
        // Plugins can contribute servers that never appear in config/read's
        // mcp_servers table. Main agents reach approved tools through the bridge.
        if let plugins = config?["plugins"]?.objectValue, !plugins.isEmpty {
            overrides["plugins"] = .object(plugins.mapValues { _ in ["enabled": false] })
        }
        return overrides
    }

    struct MainAgentMCPInventory {
        private var hasConnectedIDEBridge = false
        private var cursors = Set<String>()

        mutating func nextCursor(after page: JSONValue, cwd: String) throws -> String? {
            func failure(_ detail: String) -> CodexError {
                .startupFailed(method: "mcpServerStatus/list", directory: cwd, detail: detail)
            }

            guard let servers = page["data"]?.arrayValue else { throw failure("Missing MCP server inventory.") }
            for server in servers {
                let name = server["name"]?.stringValue ?? "(unknown)"
                let status = server["runtimeStatus"]?.stringValue ?? "unknown"
                if name == "rxcode-ide", server["pluginId"]?.stringValue == nil, status == "connected" {
                    hasConnectedIDEBridge = true
                } else if status != "disabled" {
                    throw failure("Unexpected MCP connection state for \(name): \(status).")
                }
            }
            if let cursor = page["nextCursor"], !cursor.isNull {
                guard let value = cursor.stringValue, !value.isEmpty, cursors.insert(value).inserted else {
                    throw failure("Invalid MCP inventory cursor.")
                }
                return value
            }
            guard hasConnectedIDEBridge else { throw failure("The RxCode tool connection is unavailable.") }
            return nil
        }
    }

    /// Config for a main agent's turn: no shell, no nested agents, no other way to
    /// act on the Mac. Servers besides RxCode's own are already disabled.
    static func toolRoleOverrides(_ role: AgentToolRole) -> [String] {
        guard role == .mainAgent else { return [] }
        let features = ["shell_tool", "unified_exec", "multi_agent", "multi_agent_v2", "apps", "plugins", "browser_use", "browser_use_external", "in_app_browser",
                        "computer_use", "image_generation", "code_mode", "hooks"]
        return features.flatMap { ["-c", "features.\($0)=false"] }
    }

    /// Holds one turn to reading, whatever the conversation's permission mode is.
    static func restrictToMainAgent(_ params: inout [String: JSONValue]) {
        params["sandboxPolicy"] = .object(["type": .string("readOnly"), "networkAccess": .bool(false)])
        params["approvalPolicy"] = .string("on-request")
        params["approvalsReviewer"] = .string("user")
    }

    static let planModeInstructions = """
    Plan mode is enabled. Produce a clear, step-by-step plan using the update_plan tool. \
    Do not modify files; do not run commands that mutate state. \
    Read-only inspection is allowed. End with a concise summary of the proposed plan and \
    wait for the user to disable plan mode before making changes.
    """

    /// Developer-role instructions handed to Codex on `thread/start`. Tells the
    /// agent about the IDE-provided `rxcode-ide` MCP server — cross-project
    /// chat, thread history, running jobs, usage, and durable cross-session
    /// memory. Only emitted when the IDE MCP bridge is wired into the turn.
    static let ideToolsDeveloperInstructions = """
    # RxCode IDE tools

    You are running inside RxCode, a desktop IDE that hosts multiple projects, \
    each with its own chat threads and agents. RxCode wires in a local MCP \
    server named `rxcode-ide`; its tools appear in your available tools list. \
    Use them to coordinate with other agents and to read editor state:

    - `ide__get_projects` — list every project registered in RxCode, so you \
    can discover sibling projects to read or message.
    - `ide__get_stories` — list stories on a project's task board before \
    linking a new task to one.
    - `ide__create_story` / `ide__create_task` — record user-requested work \
    from a chat, in this or any other project (`project_id`). Pass \
    `story_id` to place a task in an existing story, and \
    `starts_after_task_ids` to run a task only after every listed task is ready.
    - `ide__create_scheduled_task` — when the user asks for work to run \
    periodically, propose a cron-scheduled prompt. RxCode asks the user to \
    confirm it and the call returns whether it was added.
    - `ide__link_story` — share a story with other projects so work spanning \
    several projects is tracked under one story.
    - `ide__get_tasks` / `ide__get_task_status` — list tasks by project, \
    story, or column, and check a task's implementation status and latest \
    thread messages.
    - `ide__update_task` / `ide__delete_task` — edit task \
    fields (including provider/model) or delete a task by id. Deleting keeps its chat thread.
    - `ide__task_views` — list, create, update, delete, or reorder saved task views, including filters, layout, visibility, default selection, and column sorting.
    - `ide__list_agent_models` — list Claude, Codex, and enabled ACP clients with their supported model ids.
    - `ide__run_task` — start a task's agent in its project, or send a \
    follow-up to its thread. This triggers a real agent run that may consume \
    tokens; poll `ide__get_task_status` for progress.
    - `ide__get_threads` — list or natural-language search chat threads across \
    projects.
    - `ide__get_thread_messages` — fetch the message history of a specific \
    thread by id.
    - `ide__send_to_thread` — talk to another project's agent: send a prompt \
    to an existing thread or start a new thread in a project. This triggers a \
    real agent run that may consume tokens; it returns the other agent's reply.
    - `ide__get_running_jobs` / `ide__get_job_output` — inspect run-profile \
    jobs executing in the IDE.
    - `ide__get_usage` — current rate-limit / token usage.
    - `ide__show_ui` — show the user an interactive native UI inline in the \
    chat (json-render style spec: cards, tables, tabs, steps, stats, charts, \
    code). This is the preferred way to present structured answers; see \
    "Visual answers first" below. Keep it inline (the default); pass \
    `presentation: "dialog"` only when the user explicitly asks for a dialog.
    - `ide__ask_user` — ask a question in the IDE sheet and wait for the user's \
    answer. Available in every mode; use it when the native question tool is unavailable.
    - `ide__show_confirmation` — ask the user to confirm or cancel an action \
    in a native confirmation dialog and wait for the answer. Use it before \
    hard-to-undo steps such as deleting, overwriting, or pushing.

    Reach for these when a task spans projects rather than guessing. Prefer \
    reading threads first; only use `ide__send_to_thread` when you actually \
    need another agent to act, since it costs tokens.

    ## Visual answers first

    Prioritize `ide__show_ui` over Markdown whenever an answer has structure \
    the user benefits from seeing: comparisons or option trade-offs, \
    architecture and flow walkthroughs, plans and step lists, status or \
    progress of tasks, threads, and projects, metrics and usage, test, build, \
    or review results, and summaries of changes you made. Reach for it before \
    writing a Markdown table, a long bulleted list, or a multi-section \
    summary. After the view is shown, reply with only a short plain-text \
    takeaway; do not repeat the view's content in text. Use plain text alone \
    for short conversational replies, single facts, quick confirmations, and \
    code the user will copy. Build views from real data only — never invent \
    numbers, totals, or statuses to fill a layout.

    RxCode also persists durable memories across sessions. Use these tools to \
    recall saved preferences and to store only explicit user-requested memory:

    - `ide__memory_search` — before starting a task, search for saved \
    preferences, facts, or decisions relevant to it instead of asking the \
    user to repeat themselves.
    - `ide__memory_add` — only when the user explicitly asks you to remember \
    something, states a stable preference, or gives a recurring instruction \
    for future/next-time agent runs ("remember…", "from now on…", \
    "always…", "next time…"). Set `kind` \
    (`preference`/`fact`/`decision`) and `scope` (`global` for cross-project, \
    `project` for repo-specific).
    - `ide__memory_update` — when saved information changes, update the \
    existing entry by `id` rather than adding a duplicate.
    - `ide__memory_delete` — remove a memory by `id` when it is no longer valid.

    When the user asks for a report or briefing, write it as a document \
    briefing: `ide__briefing_create` (Markdown or HTML, starts as a draft), \
    `ide__briefing_add_file` / `ide__briefing_delete_file` for images, \
    videos, and files, `ide__briefing_update` to edit, and \
    `ide__briefing_publish` to show it on the briefing timeline. Use \
    `ide__briefing_list` / `ide__briefing_get` to find and read existing \
    briefings, and `ide__briefing_delete` only when the user asks. The \
    briefing title is shown above its content, so do not repeat the title as \
    a heading in the content.
    \(IDEToolRegistry.codingPlanBriefingInstructions)
    Published briefings may be emailed to the user automatically after your \
    run. Call `ide__send_notification` only when the user or a \
    scheduled task's prompt asks to be notified or emailed (pass \
    `briefing_id` to send a briefing).

    Do not store completed work, build results, files changed, available \
    tools, routine requests, or other transient task details.
    """

    /// True when the `rxcode-ide` MCP bridge is present in the `-c` overrides.
    static func includesIDEServer(_ overrides: [String]) -> Bool {
        overrides.contains { $0.hasPrefix("mcp_servers.rxcode-ide=") }
    }

    static func codexApprovalPolicy(permissionMode: PermissionMode, planMode: Bool) -> String {
        if planMode { return "on-request" }
        switch permissionMode {
        case .default, .plan: return "untrusted"
        case .acceptEdits, .auto: return "on-request"
        case .bypassPermissions: return "never"
        }
    }

    /// Auto hands approval requests to Codex's own `auto_review` reviewer, which
    /// judges each escalation by risk instead of approving everything. Every other
    /// mode keeps approvals with the user. Sent on every turn so switching away
    /// from Auto takes the reviewer back out.
    static func codexApprovalsReviewer(permissionMode: PermissionMode, planMode: Bool) -> String {
        !planMode && permissionMode == .auto ? "auto_review" : "user"
    }

    static func codexSandboxMode(permissionMode: PermissionMode, planMode: Bool) -> String {
        if planMode { return "read-only" }
        switch permissionMode {
        case .bypassPermissions: return "danger-full-access"
        default: return "workspace-write"
        }
    }

    static func codexSandboxPolicy(permissionMode: PermissionMode, planMode: Bool) -> JSONValue {
        if planMode {
            return .object(["type": .string("readOnly"), "networkAccess": .bool(false)])
        }
        switch permissionMode {
        case .bypassPermissions:
            return .object(["type": .string("dangerFullAccess")])
        default:
            return .object(["type": .string("workspaceWrite")])
        }
    }

    /// Request id for `turn/steer`. The turn's own handshake uses 1-3 and the
    /// loop dispatches on those, so steering picks an id outside that range —
    /// its reply is not something the loop needs to correlate.
    static let steerRequestId = 100

    /// The live turn id from a `turn/started` notification.
    static func startedTurnId(from params: [String: JSONValue]) -> String? {
        params["turn"]?.objectValue?["id"]?.stringValue
    }

    static func request(id: Int, method: String, params: [String: JSONValue]) -> JSONValue {
        request(id: id, method: method, params: .object(params))
    }

    static func request(id: Int, method: String, params: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params])
    }

    static func response(id: String, result: [String: JSONValue]) -> JSONValue {
        let idValue = Double(id).map(JSONValue.number) ?? .string(id)
        return .object(["jsonrpc": .string("2.0"), "id": idValue, "result": .object(result)])
    }

    static func notification(method: String, params: [String: JSONValue]) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(params)])
    }

    static func writeJSONLine(_ value: JSONValue, to handle: FileHandle) throws {
        let data = try JSONEncoder().encode(value)
        try handle.write(contentsOf: data)
        try handle.write(contentsOf: Data([0x0A]))
    }

    static func decodeObject(_ line: String) -> [String: JSONValue]? {
        guard let data = line.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return value.objectValue
    }

    static func decodeJSONValue(_ text: String) -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }
}
