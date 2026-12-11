import Foundation

/// Tools only an agent's own threads see. They are not part of `allTools`;
/// `AppState.ideAvailableTools(forSession:)` adds them for sessions that
/// belong to an agent from the Agents tab.
extension IDEToolRegistry {
    private static func object(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
        return .object(schema)
    }

    private static func string(_ description: String, enum values: [String]? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("string"), "description": .string(description)]
        if let values { schema["enum"] = .array(values.map(JSONValue.string)) }
        return .object(schema)
    }

    private static func number(_ description: String) -> JSONValue {
        .object(["type": .string("number"), "description": .string(description)])
    }

    private static func boolean(_ description: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }

    public static let agentMemoryTool = IDETool(
        name: "ide__agent_memory",
        description: "Read and maintain your own durable memory as an RxCode agent. action=list returns every note; add saves a new note; update replaces a note's content; delete removes one. Save preferences, facts and decisions worth keeping across conversations. Keep notes short and current; update instead of duplicating.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list, add, update or delete.", enum: ["list", "add", "update", "delete"]),
            "id": string("Note id for update and delete."),
            "content": string("Note text for add and update."),
            "kind": string("preference, fact, decision or note. Defaults to note.", enum: ["preference", "fact", "decision", "note"]),
        ], required: ["action"])
    )

    public static let agentRenameTool = IDETool(
        name: "ide__agent_rename",
        description: "Change your own display name in RxCode. The new name appears on your profile and in future conversations.",
        visibility: .alwaysIDEOnly,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object(["name": string("Your new display name.")]),
            "required": .array([.string("name")]),
            "additionalProperties": .bool(false),
        ])
    )

    public static let agentSpawnSubagentTool = IDETool(
        name: "ide__agent_spawn_subagent",
        description: "Assign work to a helper, which does it in the background in its own thread and reports back to your conversation. Editing files, running commands and tests, and opening pull requests always go through this tool. Pass job_id to send a correction or follow-up to a helper you already assigned; it continues the same work. Pass thread_id to use a thread the user named: it keeps its history, branch, folder and permissions, and a busy thread takes the work next. Pass project_id for a new helper that works in that project. Otherwise a new helper starts in your own folder. Returns the job id immediately.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "title": string("Short name shown in the Subagents list. Required for new work."),
            "prompt": string("Complete instructions, or the correction when job_id is given. Include everything the user asked for, with attached file paths."),
            "done_when": string("What must be true for the work to count as finished."),
            "job_id": string("An existing job to correct or continue."),
            "thread_id": string("An existing thread to assign the work to, from ide__get_threads."),
            "project_id": string("A project for a new helper to work in, from ide__get_projects."),
            "provider": string("Optional provider for a new helper: claudeCode, codex, acp or localAgent."),
            "model": string("Optional model id for that provider."),
        ], required: ["prompt"])
    )

    public static let agentRunBackgroundTaskTool = IDETool(
        name: "ide__agent_run_background_task",
        description: "Run a shell command in the background with /bin/zsh -lc. Returns the job id immediately; you are told in this thread when it exits, with its exit status and output tail. Use it for builds, downloads and long scripts. The command runs with the user's privileges, so never run destructive commands without the user's approval.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "title": string("Short name shown in the jobs list."),
            "command": string("The shell command line."),
            "working_directory": string("Optional absolute folder. Defaults to your working folder."),
            "timeout_seconds": number("Optional limit after which the command is stopped. Defaults to 3600, at most 86400."),
        ], required: ["title", "command"])
    )

    public static let agentJobsTool = IDETool(
        name: "ide__agent_jobs",
        description: "Inspect and cancel the work you assigned. action=list returns recent jobs with where each one stands; get returns one job with its helper's reports; cancel stops it and clears its future checks. Cancelling work that is still waiting leaves the thread's current work running.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list, get or cancel.", enum: ["list", "get", "cancel"]),
            "job_id": string("Job id for get and cancel."),
            "include_finished": boolean("For list: include finished jobs. Defaults to true."),
        ], required: ["action"])
    )

    public static let agentHooksTool = IDETool(
        name: "ide__agent_hooks",
        description: "Choose which RxCode events you hear about. action=list returns every available hook with what it means, the fields its events carry and whether you follow it; subscribe starts listening to one hook; unsubscribe stops. Each hook is a separate choice, and repeating a choice is harmless. Matching events arrive in your conversation, grouped when several happen together, so don't poll for them. Subscribe when the user asks to be told about something or to have you watch it, and unsubscribe when they no longer want it.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list, subscribe or unsubscribe.", enum: ["list", "subscribe", "unsubscribe"]),
            "hook": string("Hook name from action=list, for subscribe and unsubscribe."),
        ], required: ["action"])
    )

    public static let agentScheduleTool = IDETool(
        name: "ide__agent_schedule",
        description: "Manage your own schedules. Each run is handled by a subagent that reports back to you when it finishes. action=list shows them; create needs name, prompt and either cron (five-field, local time) or run_at (ISO 8601, for a one-off); update changes the given fields; delete removes one; run_now starts a run immediately. Only create schedules the user asked for.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list, create, update, delete or run_now.", enum: ["list", "create", "update", "delete", "run_now"]),
            "schedule_id": string("Schedule id for update, delete and run_now."),
            "name": string("Short name."),
            "prompt": string("What the subagent should do on each run."),
            "cron": string("Five-field cron expression such as \"0 8 * * 1-5\"."),
            "run_at": string("ISO 8601 date-time for a one-off run, instead of cron."),
            "enabled": boolean("Whether the schedule runs."),
        ], required: ["action"])
    )

    public static let agentContactTool = IDETool(
        name: "ide__agent_contact",
        description: "Work with the other agents the user created in RxCode. action=list returns your teammates with what each is for and whether it is busy; send asks one teammate (by agent_id or name) to do something. The teammate works on it as itself, with its own memory, model and tools, in a separate thread. Returns a job id immediately; its reply is delivered to your conversation when it finishes, so don't poll.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list or send.", enum: ["list", "send"]),
            "agent": string("For send: the teammate's agent_id or name."),
            "title": string("For send: a short name for the request, shown in both agents' activity."),
            "message": string("For send: the complete request, with the context the teammate needs."),
        ], required: ["action"])
    )

    public static let sendAttachmentTool = IDETool(
        name: "send_attachment",
        description: "Send a photo directly in your personal Agent conversation. Pass a readable image in the conversation folder or a photo already attached to this conversation. On success RxCode posts the photo and optional caption as a chat message. The user can open it on their phone for seven days. Do not paste the image path or repeat the photo in a reply.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "path": string("Path to the photo, relative to the conversation folder or an allowed absolute path."),
            "caption": string("Optional text to show with the photo."),
            "request_id": string("Optional unique identifier for this send. Reuse it when retrying the same send."),
        ], required: ["path"])
    )

    public static let agentNotifyUserTool = IDETool(
        name: "ide__agent_notify_user",
        description: "Send the user a short message as a notification on their Mac and/or paired phone (whichever they chose in RxCode's notification settings). Opening it shows your conversation. Use it when something needs their attention while they may be away from the Mac. The message also appears in your conversation. When you are answering a helper's report, at most one message is sent.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "approval_id": string("The approval this message tells the user about, when a helper's report named one."),
            "message": string("The message, up to a few sentences. Markdown is shown as plain text in the notification."),
            "title": string("Optional notification title. Defaults to your name."),
        ], required: ["message"])
    )

    public static let agentSendTextTool = IDETool(
        name: AgentMessagingTool.Kind.text.rawValue,
        description: "Send the user one chat message. This is the only way your words reach the user: your plain reply text is never shown to them. Each call shows up as its own chat bubble, like a text in Messages, so keep every message short (usually one sentence, at most two or three) and call this tool several times in a row when you have more to say. Plain text only, except Markdown links and a code block when the code is the point.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "text": string("The message, short like a text message. Blank lines are not split into more bubbles; send another message instead."),
            "reply_to": string("Optional. The exact text of the user's message this one answers, to show it as a quoted reply. Use it only when it would otherwise be unclear what you are answering."),
        ], required: ["text"])
    )

    public static let agentSendImageTool = IDETool(
        name: AgentMessagingTool.Kind.image.rawValue,
        description: "Send the user one or more image files from this Mac (PNG, JPEG, GIF, HEIC, WebP…) as photos in the chat. Pass absolute paths, or paths relative to your working directory. Several images sent in one call show as one swipeable stack of photos, like an album in Messages, so send related images together in one call instead of one call each. RxCode keeps a copy, so the files can change or be deleted afterwards. The user's phone downloads an encrypted copy that is kept for 7 days. Send any words about them with ide__agent_send_text.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "paths": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "minItems": .number(1),
                "maxItems": .number(Double(AgentMessagingTool.imageLimit)),
                "description": .string("Paths of the image files, in the order to show them. Up to \(AgentMessagingTool.imageLimit) images, each up to 25 MB."),
            ]),
            "path": string("Path of a single image file. Use paths for several images."),
        ])
    )

    public static let agentSendAttachmentTool = IDETool(
        name: AgentMessagingTool.Kind.attachment.rawValue,
        description: "Send the user any file from this Mac (PDF, document, archive, log…) as an attachment in the chat. Pass the file's absolute path, or a path relative to your working directory. RxCode keeps a copy, so the file can change or be deleted afterwards. The user's phone downloads an encrypted copy that is kept for 7 days. Use ide__agent_send_image for pictures.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "path": string("Path of the file, up to 25 MB."),
        ], required: ["path"])
    )

    public static let agentTapbackTool = IDETool(
        name: AgentMessagingTool.Kind.tapback.rawValue,
        description: "React to one of the user's messages with a tapback, like in Messages. The reaction appears as a badge on their message. Use it to acknowledge the latest message; when acknowledgment is all a message needs, a tapback alone is the whole reply. reaction=remove takes your reaction back.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "reaction": string("The reaction.", enum: AgentMessagingTool.reactions),
            "message": string("The exact text of the user's message you react to, with whitespace collapsed to single spaces. For a message that starts with a reply quote, use only their new text. For a photo, use its label, such as \"Photo 1 in message <uuid>\"."),
        ], required: ["reaction", "message"])
    )

    /// Tools the agent talks to the user with in its own conversation.
    public static let agentMessagingTools = [agentSendTextTool, agentSendImageTool, agentSendAttachmentTool, agentTapbackTool]

    public static let callUserTool = IDETool(
        name: "ide__call_user",
        description: "Call the user's iPhone, like a phone call from a person: it rings with the system incoming-call screen, even when the phone is locked. If they answer, you keep talking by voice in this same conversation. RxCode checks the user's calendar first. When they are in a meeting, or their availability can't be read, the phone doesn't ring and your message is sent instead, so don't send another one. Returns at once with status ringing or messaged; a call stops ringing after about 45 seconds if they don't pick up. Call when something is urgent, when talking is clearly easier than texting, or when the user asked you to call. Don't call for routine updates.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "message": string("What to tell the user in one or two sentences. Sent as a message if the phone can't ring now."),
            "approval_id": string("The approval this call is about, when a helper's report named one."),
        ], required: ["message"])
    )

    public static let agentSuppliedToolsTool = IDETool(
        name: "ide__agent_supplied_tools",
        description: "Use tools from the user's own MCP servers that they allowed for you. action=list returns each tool with its server, what it is for and its input schema; call runs one. Calling tools go through the same calendar check as ide__call_user: when the user is busy, message is sent instead and the tool does not run.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list or call.", enum: ["list", "call"]),
            "server": string("For call: the server name."),
            "tool": string("For call: the tool name."),
            "arguments": .object(["type": .string("object"), "description": .string("For call: the tool's arguments.")]),
            "message": string("For call, required for tools that call the user: what to send if they can't be called now."),
            "approval_id": string("The approval this contact is about, when a helper's report named one."),
        ], required: ["action"])
    )

    public static let helperReportTool = IDETool(
        name: "ide__assignment_report",
        description: "Tell the main agent you work for something before you finish: an update worth passing on, a question, or a failure that blocks you. It decides whether to involve the user. Your final message is reported automatically, so don't repeat it here.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "kind": string("update, question or failure.", enum: ["update", "question", "failure"]),
            "message": string("What happened or what you need, complete enough to act on."),
        ], required: ["kind", "message"])
    )

    public static let helperCheckTool = IDETool(
        name: "ide__assignment_check_later",
        description: "Ask to be woken in this thread later to check on something, such as a build or a review, instead of waiting or polling. The assignment stays open until then. action=schedule needs reason and either in_minutes or at; cancel clears every check you asked for. Finish your turn after scheduling.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("schedule or cancel.", enum: ["schedule", "cancel"]),
            "in_minutes": number("Minutes from now, at least 1."),
            "at": string("ISO 8601 date-time, instead of in_minutes."),
            "reason": string("What to check, in a few words. Shown to the user."),
            "prompt": string("Optional instructions for yourself at that time."),
        ], required: ["action"])
    )

    public static let computerScreenshotTool = IDETool(
        name: "ide__computer_screenshot",
        description: "Take a screenshot of one of the Mac's displays. Returns the image and its pixel size; ide__computer_action coordinates use this pixel space. Lists the displays when there are several.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "display_id": number("Optional display id. Defaults to the main display."),
        ])
    )

    public static let computerActionTool = IDETool(
        name: "ide__computer_action",
        description: "Operate the Mac's mouse and keyboard, then return a fresh screenshot. Coordinates are pixels in the latest ide__computer_screenshot of the same display. Actions: click, double_click, right_click, move, drag (x,y to to_x,to_y), scroll (direction and amount in pixels), type (text), key (a combination like cmd+space, return or ctrl+shift+tab), wait (seconds).",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("The action.", enum: ["click", "double_click", "right_click", "move", "drag", "scroll", "type", "key", "wait"]),
            "x": number("Horizontal pixel position."),
            "y": number("Vertical pixel position."),
            "to_x": number("Drag end, horizontal pixel."),
            "to_y": number("Drag end, vertical pixel."),
            "direction": string("Scroll direction.", enum: ["up", "down", "left", "right"]),
            "amount": number("Scroll distance in pixels. Defaults to 400."),
            "text": string("Text to type."),
            "keys": string("Key combination for action=key."),
            "seconds": number("Seconds to wait for action=wait, at most 10."),
            "display_id": number("Display the coordinates belong to. Defaults to the main display."),
        ], required: ["action"])
    )

    public static let computerDelegateTool = IDETool(
        name: "ide__computer_delegate",
        description: "Hand one concrete GUI task to the open-source computer-use agent (cua), which sees the screen and operates the mouse and keyboard with its own vision model. Returns its report. Use small, specific tasks and check results before continuing.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "task": string("One concrete task, such as \"open System Settings and turn on Do Not Disturb\"."),
        ], required: ["task"])
    )

    /// Tools for an agent's own threads, by role and computer-use driver. What a
    /// role may not use is left out here and refused again when called.
    public static func agentHubTools(
        isConversation: Bool,
        notifiesPhone: Bool,
        computerUse: AgentComputerUseDriver?,
        hasTeammates: Bool = false,
        canSendAttachments: Bool = false,
        role: AgentToolRole = .direct,
        chatsWithUser: Bool = true
    ) -> [IDETool] {
        var tools = [agentMemoryTool]
        if isConversation {
            if chatsWithUser { tools += agentMessagingTools }
            tools += [agentRenameTool, agentSpawnSubagentTool, agentJobsTool, agentScheduleTool, agentHooksTool]
            if hasTeammates { tools.append(agentContactTool) }
            tools.append(agentSuppliedToolsTool)
            if canSendAttachments { tools.append(sendAttachmentTool) }
        }
        tools.append(agentRunBackgroundTaskTool)
        if notifiesPhone { tools.append(agentNotifyUserTool) }
        switch computerUse {
        case .native: tools += [computerScreenshotTool, computerActionTool]
        case .openSource: tools.append(computerDelegateTool)
        case nil: break
        }
        return tools.filter { AgentToolRoles.denial(of: $0.name, role: role) == nil }
    }

    /// Tools of a turn doing assigned work, whichever project its thread is in.
    public static let helperTools = [helperReportTool, helperCheckTool]

    /// The names of every tool RxCode's server can offer, for clients that need
    /// an allowlist. What a session may really use is decided by RxCode.
    public static var everyToolName: [String] {
        allTools.map(\.name) + memoryDatabaseTools.map(\.name) + agentHubToolNames.sorted() + helperTools.map(\.name) + [callUserTool.name]
    }

    /// Every agent and computer-use tool name, for dispatch.
    public static let agentHubToolNames: Set<String> = Set([
        agentMemoryTool.name, agentRenameTool.name, agentSpawnSubagentTool.name, agentRunBackgroundTaskTool.name, agentJobsTool.name,
        agentScheduleTool.name, agentHooksTool.name, agentContactTool.name, agentNotifyUserTool.name, computerScreenshotTool.name, computerActionTool.name,
        computerDelegateTool.name, agentSuppliedToolsTool.name, sendAttachmentTool.name,
    ]).union(AgentMessagingTool.names)
}
