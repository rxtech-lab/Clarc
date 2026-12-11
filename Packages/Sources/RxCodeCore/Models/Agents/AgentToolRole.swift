import Foundation

/// What a turn may do, decided by who it works for.
public enum AgentToolRole: String, Sendable, Codable, Hashable {
    /// An agent's own conversation: talks, assigns, inspects and contacts the user.
    case mainAgent
    /// A turn doing assigned work. It reports to its main agent, never to the user.
    case helper
    /// An agent answering another agent's request in its own thread. It may work
    /// and assign, but the agent that asked decides whether to contact the user.
    case teammate
    /// A thread the user runs themselves. Nothing is withheld.
    case direct
}

/// Tool limits a provider must apply to one turn.
public struct BackendToolPolicy: Sendable, Equatable {
    public let role: AgentToolRole
    /// Provider-facing names withheld from the turn, such as `mcp__phone__call`.
    public let disallowedTools: [String]

    public init(role: AgentToolRole = .direct, disallowedTools: [String] = []) {
        self.role = role
        self.disallowedTools = disallowedTools
    }

    public static let unrestricted = BackendToolPolicy()

    /// Claude Code's own tools a main agent keeps: it can look, not change or run.
    public static let mainAgentClaudeTools = ["Read", "Glob", "Grep", "WebSearch", "WebFetch"]
    /// Claude Code tools that change files, run commands or start agents outside
    /// the job list. Named as well as left out of `--tools`, so a newer CLI that
    /// adds one to its defaults still can't use it.
    public static let mainAgentWithheldClaudeTools = [
        "Bash", "BashOutput", "KillShell", "KillBash", "Edit", "MultiEdit", "Write", "NotebookEdit",
        "Task", "Agent", "Skill", "SlashCommand", "Monitor", "CronCreate", "CronDelete", "EnterWorktree",
    ]
    /// Read-only tools of the built-in local agent.
    public static let mainAgentLocalTools = ["read", "glob", "grep", "list", "webfetch", "websearch", "todowrite", "question"]
}

extension AgentProvider {
    /// Whether RxCode can hold this provider to the main agent's limits. ACP
    /// clients run their own tools without telling RxCode first, and Flowcy has
    /// no way to assign work, so both can only run helpers or ordinary chats.
    public var supportsMainAgentRole: Bool {
        switch self {
        case .claudeCode, .codex, .localAgent: true
        case .acp, .flowcy: false
        }
    }
}

/// Which of RxCode's own tools each role is offered. The same check runs again
/// when a tool is called.
public enum AgentToolRoles {
    /// Ways to reach the user directly. A helper reports to its main agent instead.
    public static let contactTools: Set<String> = Set([
        IDEToolRegistry.agentNotifyUserTool.name, IDEToolRegistry.callUserTool.name,
        IDEToolRegistry.agentSuppliedToolsTool.name, IDEToolRegistry.sendAttachmentTool.name, "ide__send_notification",
    ]).union(AgentMessagingTool.names)

    /// Tools only a turn doing assigned work can use.
    public static let helperTools: Set<String> = [
        IDEToolRegistry.helperReportTool.name, IDEToolRegistry.helperCheckTool.name,
    ]

    /// Tools only the main agent itself can use.
    static let mainAgentTools: Set<String> = [
        IDEToolRegistry.agentSpawnSubagentTool.name, IDEToolRegistry.agentJobsTool.name,
        IDEToolRegistry.agentScheduleTool.name, IDEToolRegistry.agentHooksTool.name,
        IDEToolRegistry.agentRenameTool.name, IDEToolRegistry.agentContactTool.name,
    ]

    private static let conversationTools = mainAgentTools.union(AgentMessagingTool.names).union([
        IDEToolRegistry.agentMemoryTool.name, IDEToolRegistry.agentNotifyUserTool.name,
        IDEToolRegistry.callUserTool.name, IDEToolRegistry.agentSuppliedToolsTool.name, IDEToolRegistry.sendAttachmentTool.name,
        "ide__ask_user", "ide__show_ui", "ide__set_todos", "ide__get_projects", "ide__get_stories",
        "ide__get_threads", "ide__get_thread_messages", "ide__get_thread_detail", "ide__get_tasks",
        "ide__get_task_status", "ide__get_running_jobs", "ide__get_job_output", "ide__get_usage",
        "ide__search_docs", "ide__memory_search", "ide__list_coding_plans", "ide__list_coding_plan_versions",
        "ide__get_coding_plan_version",
    ])

    /// Why `role` may not use `name`, or `nil` when it may.
    public static func denial(of name: String, role: AgentToolRole) -> String? {
        if IDEToolRegistry.memoryDatabaseReadTools.contains(name) { return nil }
        if IDEToolRegistry.memoryDatabaseWriteTools.contains(name) {
            return role == .direct || role == .mainAgent ? nil : "This assignment has read-only access to the agent memory database."
        }
        switch role {
        case .direct:
            return helperTools.contains(name) ? "\(name) is only available while working on an assignment." : nil
        case .mainAgent:
            if !conversationTools.contains(name) {
                return "\(name) does work that belongs to a helper. Assign it with \(IDEToolRegistry.agentSpawnSubagentTool.name)."
            }
            return nil
        case .teammate:
            if contactTools.contains(name) {
                return "Your reply goes to the agent that asked, which decides whether to contact the user."
            }
            return helperTools.contains(name) ? "\(name) is only available to helpers." : nil
        case .helper:
            if contactTools.contains(name) {
                return "Helpers report to their main agent, which decides whether to contact the user. Use \(IDEToolRegistry.helperReportTool.name)."
            }
            return mainAgentTools.contains(name) ? "\(name) belongs to the main agent." : nil
        }
    }
}
