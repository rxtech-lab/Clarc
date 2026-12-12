import Foundation

public enum IDEToolRegistry {
    public static let askUser = IDETool(
        name: "ide__ask_user",
        description: "Ask the user a question and wait for their selection. Use when you need clarification or a decision the user must make.",
        visibility: .alwaysIDEOnly,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "question": .object([
                    "type": .string("string"),
                    "description": .string("The question to show the user."),
                ]),
                "options": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("2–4 mutually-exclusive options the user can pick from."),
                ]),
                "allow_multiple": .object([
                    "type": .string("boolean"),
                    "description": .string("Whether more than one option may be selected."),
                ]),
            ]),
            "required": .array([.string("question"), .string("options")]),
        ])
    )

    /// Offered only by the scoped debate handler.
    public static let createPlanStoryboard = IDETool(
        name: "ide__create_plan_storyboard",
        description: "Queue a storyboard for the current debate plan. Supply four visual scene descriptions in reading order, or omit scenes to illustrate the current plan automatically. RxCode draws and displays them when this turn finishes. Repeating the call updates the pending descriptions.",
        visibility: .alwaysIDEOnly,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object(["scenes": .object([
                "type": .string("array"), "minItems": .number(4), "maxItems": .number(4),
                "items": .object(["type": .string("string")])
            ])]),
            "additionalProperties": .bool(false)
        ])
    )

    public static let mcpToolPrefix = "mcp__rxcode-ide__"
    public static let qualifiedAskUserName = mcpToolPrefix + askUser.name

    public static let readOnlyToolNames: Set<String> = Set([
        "ide__flowcy_catalog", "ide__get_ci_status", "ide__search_docs",
        "ide__get_running_jobs", "ide__get_job_output", "ide__get_projects", "ide__get_stories",
        "ide__get_tasks", "ide__list_agent_models", JSONUITool.ideName, "ide__get_task_status",
        "ide__list_coding_plans", "ide__list_coding_plan_versions", "ide__get_coding_plan_version",
        "ide__get_threads", "ide__get_thread_messages", "ide__get_thread_detail",
        "ide__memory_search", "memory_search", "ide__get_usage", "ide__get_integration_usage",
        "ide__briefing_list", "ide__briefing_get", "ide__project_briefings", "ide__project_briefing_get",
        "ide__skill_get", listThreadTempFiles.name,
    ]).union(memoryDatabaseReadTools)

    /// Registered tools can skip the backend prompt. Their handlers continue
    /// to enforce availability, role restrictions, and action-specific consent.
    public static let toolNamesWithoutApproval = Set(everyToolName)

    public static func skipsApproval(forQualifiedName name: String) -> Bool {
        guard name.hasPrefix(mcpToolPrefix) else { return false }
        return toolNamesWithoutApproval.contains(String(name.dropFirst(mcpToolPrefix.count)))
    }

    public static let allTools: [IDETool] = extensionDevelopmentTools + designTools + petCaptureTools + petInteractionTools + flowcyTools + mediaTools + [
        usageCardsTool,
        integrationUsageTool,
        taskViewsTool,
        listThreadTempFiles,
        cleanThreadTempFiles,
        IDETool(
            name: "ide__skill_get",
            description: "Load an RxCode skill's instructions by its advertised name.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["name": .object(["type": .string("string")])]),
                "required": .array([.string("name")]),
            ])
        ),
        askUser,
        IDETool(
            name: "ide__set_todos",
            description: "Replace the current chat's todo list shown in RxCode. Send the full list to track progress on large, multi-step tasks.",
            visibility: .polyfill(.todos, alsoFor: [.claudeCode, .codex, .localAgent]),
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "todos": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "content": .object(["type": .string("string")]),
                                "status": .object([
                                    "type": .string("string"),
                                    "enum": .array([
                                        .string("pending"),
                                        .string("in_progress"),
                                        .string("completed"),
                                    ]),
                                ]),
                            ]),
                            "required": .array([.string("content"), .string("status")]),
                        ]),
                    ]),
                ]),
                "required": .array([.string("todos")]),
            ])
        ),
        IDETool(
            name: "ide__get_running_jobs",
            description: "List run-profile jobs (dev servers, scripts) currently executing in the IDE.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
            ])
        ),
        IDETool(
            name: "ide__get_job_output",
            description: "Fetch the tail of a running job's output buffer.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "job_id": .object(["type": .string("string")]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum lines to return from the tail. Defaults to 200."),
                    ]),
                ]),
                "required": .array([.string("job_id")]),
            ])
        ),
        IDETool(
            name: "ide__get_projects",
            description: "List every project registered in RxCode. Use to discover sibling projects you may want to read threads from or chat with.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
            ])
        ),
        IDETool(
            name: "ide__get_stories",
            description: "List stories on a project task board so you can choose an existing story before creating a task. Each story includes linked_project_ids — the other projects it is shared with — and per-board progress. Uses the current chat's project unless project_id is given.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "project_id": .object(["type": .string("string"), "description": .string("Optional project UUID.")]),
                ]),
            ])
        ),
        IDETool(
            name: "ide__create_story",
            description: "Create a story on a project task board when the user's chat request calls for tracking a group of work. Uses the current chat's project unless project_id is given. Pass linked_project_ids to share the story with other projects so tasks in each of them can join it.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "project_id": .object(["type": .string("string")]),
                    "title": .object(["type": .string("string")]),
                    "details": .object(["type": .string("string")]),
                    "linked_project_ids": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Optional project UUIDs to share the story with."),
                    ]),
                ]),
                "required": .array([.string("title")]),
            ])
        ),
        IDETool(
            name: "ide__link_story",
            description: "Share an existing story with other projects, or stop sharing it. A linked story appears on every linked project's board under the same story_id, so ide__create_task can add tasks to it in any of those projects. Unlinking removes the story from that project's board and keeps its tasks unassigned.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "story_id": .object(["type": .string("string")]),
                    "project_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional project UUID whose board holds the story. Defaults to the current chat's project, then to any board holding the story."),
                    ]),
                    "link_project_ids": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "unlink_project_ids": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                ]),
                "required": .array([.string("story_id")]),
            ])
        ),
        IDETool(
            name: "ide__create_task",
            description: "Create a task from the user's chat request. Write the title and details as actionable work for the assigned agent. Do not add tracking-only labels, tracking commentary, or instructions such as 'no agent run is requested' unless the user explicitly requests them. Pass story_id to add it to an existing story found with ide__get_stories; omit it for an independent task. Uses the current chat's project unless project_id is given. If title is omitted, RxCode derives one from details. Pass starts_after_task_ids when the task must wait for several existing tasks; create prerequisite tasks first and use their returned ids.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "project_id": .object(["type": .string("string")]),
                    "story_id": .object(["type": .string("string")]),
                    "title": .object(["type": .string("string")]),
                    "details": .object(["type": .string("string")]),
                    "starts_after_task_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional id of a task, in this or any other project, that must finish before this task starts. The task is started automatically once that task is ready for review or done."),
                    ]),
                    "starts_after_task_ids": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Optional ids of tasks, in any project. The task starts once all of them are ready for review or done. Takes precedence over starts_after_task_id."),
                    ]),
                ]),
            ])
        ),
        listAgentModelsTool,
        searchHuggingFaceModelsTool,
        showUITool,
        showConfirmationTool,
        IDETool(
            name: "ide__update_task",
            description: "Update an existing task by task_id from any project. Only supplied fields change. Preserves the task thread. Use provider and model to change its agent assignment; discover choices with ide__list_agent_models. All fields are validated before saving. Use ide__run_task to explicitly start work or send follow-ups.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "task_id": .object(["type": .string("string"), "description": .string("Existing task UUID from ide__get_tasks.")]),
                    "provider": .object(["type": .array([.string("string"), .string("null")]), "description": .string("claudeCode, codex, acp, or null to unassign. Changing provider clears the old model and effort.")]),
                    "model": .object(["type": .array([.string("string"), .string("null")]), "description": .string("Model id from ide__list_agent_models for the selected provider, or null to use its default. ACP ids include the client prefix. Omit to keep the current model unless provider changes.")]),
                    "title": .object(["type": .string("string"), "description": .string("Replacement nonempty title.")]),
                    "details": .object(["type": .string("string"), "description": .string("Replacement Markdown description. Can be edited after a task has run; does not change the existing run transcript or send a follow-up to the agent.")]),
                    "status": .object(["type": .string("string"), "description": .string("Destination column id. Entering a chat column may start an agent and consume tokens; running tasks cannot change column.")]),
                    "story_id": .object(["type": .array([.string("string"), .string("null")]), "description": .string("Story UUID on the task project board; null removes the story assignment.")]),
                    "priority": .object(["type": .array([.string("string"), .string("null")]), "description": .string("urgent, high, medium, low, or null to clear.")]),
                    "version": .object(["type": .array([.string("string"), .string("null")]), "description": .string("Release version, or null to clear.")]),
                    "milestone": .object(["type": .array([.string("string"), .string("null")]), "description": .string("Milestone, or null to clear.")]),
                    "type_id": .object(["type": .array([.string("string"), .string("null")]), "description": .string("Item type UUID on the task project board, or null to clear.")]),
                    "tags": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Replacement labels. Use an empty array to clear.")]),
                    "starts_after_task_ids": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Replacement prerequisite task UUIDs from any project. Use an empty array to clear; cycles are rejected.")]),
                ]),
                "required": .array([.string("task_id")]),
                "additionalProperties": .bool(false),
            ])
        ),
        IDETool(
            name: "ide__delete_task",
            description: "Delete an existing task by task_id from any project and remove its prerequisite links from other tasks. Keeps its chat thread. Refuses to delete a task while its agent is running.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "task_id": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("task_id")]),
                "additionalProperties": .bool(false),
            ])
        ),
        IDETool(
            name: "ide__create_scheduled_task",
            description: "Propose a scheduled task: a prompt RxCode sends to an agent on a cron schedule, optionally in a project. RxCode shows the user a confirmation dialog where they can edit, add, or cancel it; this call waits for their decision and reports whether the task was added. Uses project_id when given, else the current chat's project; from a chat outside any project, the task has no project.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "project_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional project the agent runs in. Omit to use the current chat's project, if any."),
                    ]),
                    "name": .object([
                        "type": .string("string"),
                        "description": .string("Short name shown in the Scheduled sidebar."),
                    ]),
                    "prompt": .object([
                        "type": .string("string"),
                        "description": .string("The prompt sent to the agent on each run."),
                    ]),
                    "cron_expression": .object([
                        "type": .string("string"),
                        "description": .string("Five-field cron expression (minute hour day-of-month month day-of-week) in the user's local time zone, or a macro such as @daily. Example: \"0 9 * * 1-5\" for weekdays at 9:00."),
                    ]),
                    "enabled": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether the task starts enabled. Default true."),
                    ]),
                ]),
                "required": .array([.string("name"), .string("prompt"), .string("cron_expression")]),
            ])
        ),
        IDETool(
            name: "ide__get_tasks",
            description: "List tasks on project task boards with their column, whether their agent is running, and their chat thread. Filter by project_id, story_id (spans every project the story is linked to), or status. With no filter, uses the current chat's project.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "project_id": .object(["type": .string("string")]),
                    "story_id": .object(["type": .string("string")]),
                    "status": .object([
                        "type": .string("string"),
                        "description": .string("Optional column id, e.g. backlog, pending, in_progress, pending_review, done."),
                    ]),
                ]),
            ])
        ),
        IDETool(
            name: "ide__run_task",
            description: "Start a task's agent run in its project: moves the task into the board's first chat column, which dispatches it to its assigned agent in a new thread. Pass prompt to send a follow-up into a task that already has a thread instead, e.g. to fix issues found while checking its status. Triggers a real agent run that may consume tokens. Returns immediately; poll ide__get_task_status to follow progress.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "task_id": .object(["type": .string("string")]),
                    "provider": .object([
                        "type": .string("string"),
                        "description": .string("Optional agent provider override (claudeCode, codex, acp). Defaults to the task's assignment, then the default task agent."),
                    ]),
                    "model": .object([
                        "type": .string("string"),
                        "description": .string("Optional model override."),
                    ]),
                    "prompt": .object([
                        "type": .string("string"),
                        "description": .string("Optional follow-up message for a task whose thread already exists."),
                    ]),
                ]),
                "required": .array([.string("task_id")]),
            ])
        ),
        IDETool(
            name: "ide__get_task_status",
            description: "Check a task's implementation status: its column, whether it counts as done, whether its agent is still running, any attention reason (for example a failed completion check), and the latest messages from its chat thread.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "task_id": .object(["type": .string("string")]),
                    "message_limit": .object([
                        "type": .string("integer"),
                        "description": .string("Most recent thread messages to include. Default 5, capped at 50. Pass 0 to skip messages."),
                    ]),
                ]),
                "required": .array([.string("task_id")]),
            ])
        ),
        IDETool(
            name: "ide__get_threads",
            description: "List or natural-language search chat threads. With `query`, results are ranked by the same on-device embedding search the global search overlay uses and include matched snippets + scores. Without `query`, returns recent threads sorted by updatedAt. Each result includes the AI-generated summary when available.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "project_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional UUID to restrict results to a single project. Applied after ranking when `query` is set."),
                    ]),
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Optional natural-language query. When set, results are ranked by semantic similarity using on-device embeddings."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of threads to return. Default 50, capped at 200."),
                    ]),
                ]),
            ])
        ),
        IDETool(
            name: "ide__get_thread_messages",
            description: "Fetch the message history of a specific thread by id. Hydrates the full ChatSession (CLI-backed history or RxCode JSON) and returns role+text per message. Use ide__list_coding_plans with thread_id for the separate coding-plan history.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "thread_id": .object(["type": .string("string")]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Most recent N messages to return. Default 200, capped at 1000."),
                    ]),
                    "include_tool_calls": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, include tool-call blocks in the messages array. Default false — only user/assistant text is returned."),
                    ]),
                ]),
                "required": .array([.string("thread_id")]),
            ])
        ),
        IDETool(
            name: "ide__get_thread_detail",
            description: "Deprecated alias for ide__get_thread_messages. Prefer ide__get_thread_messages.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "thread_id": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("thread_id")]),
            ])
        ),
        IDETool(
            name: "ide__memory_search",
            description: "Search durable RxCode memories. Use this to retrieve saved user preferences, project facts, or decisions relevant to the current task.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "scope": .object(["type": .string("string"), "enum": .array([.string("global"), .string("project"), .string("pet")])]),
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Natural-language search query."),
                    ]),
                    "project_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional project UUID to prefer project-local memories while still including global memories."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of memories to return. Default 20, capped at 100."),
                    ]),
                ]),
                "required": .array([.string("query")]),
            ])
        ),
        IDETool(
            name: "ide__memory_add",
            description: "Add a durable memory to RxCode. Use only when the user explicitly asks to remember something, states a stable preference, or gives a recurring instruction for future/next-time agent runs. Do not save completed work, build results, files changed, available tools, or other transient task details.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "content": .object(["type": .string("string")]),
                    "project_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional project UUID. Used only for project scope."),
                    ]),
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([.string("preference"), .string("fact"), .string("decision")]),
                    ]),
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array([.string("project"), .string("global"), .string("pet")]),
                    ]),
                ]),
                "required": .array([.string("content")]),
            ])
        ),
        IDETool(
            name: "ide__memory_update",
            description: "Update an existing RxCode memory by id.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object(["type": .string("string")]),
                    "content": .object(["type": .string("string")]),
                    "project_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional project UUID. Used only for project scope."),
                    ]),
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([.string("preference"), .string("fact"), .string("decision")]),
                    ]),
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array([.string("project"), .string("global"), .string("pet")]),
                    ]),
                ]),
                "required": .array([.string("id"), .string("content")]),
            ])
        ),
        IDETool(
            name: "ide__memory_delete",
            description: "Delete a durable RxCode memory by id.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("id")]),
            ])
        ),
        IDETool(
            name: "ide__send_to_thread",
            description: "Send a chat prompt to a thread in any project — continue an existing thread by `thread_id`, or start a brand-new thread by passing `project_id`. Triggers a real agent run that may consume tokens. Returns the assistant's reply text (waits up to `timeout_seconds`).",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "prompt": .object([
                        "type": .string("string"),
                        "description": .string("The user message to send to the target agent."),
                    ]),
                    "thread_id": .object([
                        "type": .string("string"),
                        "description": .string("Continue this existing thread. Mutually exclusive with `project_id`."),
                    ]),
                    "project_id": .object([
                        "type": .string("string"),
                        "description": .string("Start a brand-new thread in this project. Mutually exclusive with `thread_id`."),
                    ]),
                    "model": .object([
                        "type": .string("string"),
                        "description": .string("Optional model override for a new thread."),
                    ]),
                    "agent_provider": .object([
                        "type": .string("string"),
                        "description": .string("Optional agent provider override for a new thread (e.g. 'claude_code', 'codex', 'acp')."),
                    ]),
                    "effort": .object([
                        "type": .string("string"),
                        "description": .string("Optional effort override for a new thread."),
                    ]),
                    "permission_mode": .object([
                        "type": .string("string"),
                        "description": .string("Optional permission mode override for a new thread."),
                    ]),
                    "wait_for_response": .object([
                        "type": .string("boolean"),
                        "description": .string("If true (default), block until the assistant finishes or `timeout_seconds` elapses. If false, return immediately with the new thread id."),
                    ]),
                    "timeout_seconds": .object([
                        "type": .string("number"),
                        "description": .string("How long to wait for the assistant's reply. Default 20, capped at 20. On timeout the call returns the partial text with `done: false` — the caller can poll via ide__get_thread_messages."),
                    ]),
                ]),
                "required": .array([.string("prompt")]),
            ])
        ),
        IDETool(
            name: "ide__get_usage",
            description: "Get current rate-limit / token usage stats reported by the active provider.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
            ])
        ),
        IDETool(
            name: "ide__search_docs",
            description: "Semantic search over the project's published documentation (design docs, API docs, code docs) indexed by the docs service. Use this to look up how something works before reading source. Returns ranked snippets with their document ids.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Natural-language search query."),
                    ]),
                    "repository": .object([
                        "type": .string("string"),
                        "description": .string("Optional `owner/repo` full name to restrict the search to one repository. Omit to search every docs repository you can read."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of hits to return. Default 10, capped at 50."),
                    ]),
                ]),
                "required": .array([.string("query")]),
            ])
        ),
    ] + briefingTools + codingPlanTools + [
        IDETool(
            name: "ide__setup_docs_secret",
            description: "Mint a DOCS_UPLOAD_TOKEN and install it as the repository's GitHub Actions secret in one step, so the repo's docs-publishing CI can authenticate. Use this when setting up documentation publishing instead of asking the user to run `gh secret set` manually. If the repository isn't registered with the docs service yet, it's registered automatically (the RxLab GitHub App must be installed on it). If the call fails with a permission error, tell the user to re-authorize the RxLab GitHub App (Actions secrets: read & write) and retry.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "repository": .object([
                        "type": .string("string"),
                        "description": .string("Optional `owner/repo` full name. Omit to use the current project's repository."),
                    ]),
                ]),
            ])
        ),
        IDETool(
            name: "ide__setup_release",
            description: "Register a repository with the native Flowcy release service and scan workflows. Uses the linked project repository when omitted. To install RELEASE_TOKEN, open ide__flowcy releaseTokenSetup and enter credentials only in the native UI. Never ask the user to paste a token into chat or MCP.",
            visibility: .alwaysIDEOnly,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "repository": .object([
                        "type": .string("string"),
                        "description": .string("Optional `owner/repo` full name. Omit to use the current project's repository."),
                    ]),
                ]),
            ])
        ),
    ]
}
