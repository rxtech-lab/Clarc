import Foundation
import Testing
@testable import RxCodeCore

@Suite("Agent hub models")
struct AgentHubModelTests {
    @Test("a profile decodes from a record that only has an id")
    func tolerantProfileDecoding() throws {
        let id = UUID()
        let data = Data(#"{"id":"\#(id.uuidString)","tone":"pirate"}"#.utf8)
        let profile = try JSONDecoder().decode(AgentProfile.self, from: data)
        #expect(profile.id == id)
        #expect(profile.tone == .friendly)
        #expect(profile.notifiesPhone)
        #expect(profile.callsPhone)
        #expect(profile.computerUse == AgentComputerUseSettings())
        #expect(profile.displayName == "Untitled Agent")
        #expect(profile.subagentProjectId != id)
    }

    @Test("a profile round trips and owns both virtual projects")
    func profileRoundTrip() throws {
        let profile = AgentProfile(
            name: "  Atlas ",
            personality: "Dry humour",
            agent: TaskAgentConfig(provider: .codex, model: "gpt-5.5"),
            computerUse: AgentComputerUseSettings(isEnabled: true, mode: .openSource)
        )
        let decoded = try JSONDecoder().decode(AgentProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded == profile)
        #expect(decoded.displayName == "Atlas")
        #expect(decoded.owns(projectId: profile.id))
        #expect(decoded.owns(projectId: profile.subagentProjectId))
        #expect(!decoded.owns(projectId: UUID()))
    }

    @Test("automatic computer use picks the open-source agent for models without computer use")
    func computerUseDriverResolution() {
        var settings = AgentComputerUseSettings(isEnabled: true, mode: .automatic)
        #expect(settings.resolvedDriver(provider: .claudeCode, model: "claude-opus-5-5") == .native)
        #expect(settings.resolvedDriver(provider: .codex, model: nil) == .native)
        #expect(settings.resolvedDriver(provider: .acp, model: "gemini::gemini-3-pro") == .native)
        #expect(settings.resolvedDriver(provider: .acp, model: "opencode::deepseek-coder") == .openSource)
        #expect(settings.resolvedDriver(provider: .localAgent, model: "mlx-community/Qwen3-8B") == .openSource)
        #expect(settings.resolvedDriver(provider: .localAgent, model: "mlx-community/Qwen2.5-VL-7B") == .native)
        #expect(settings.resolvedDriver(provider: .flowcy, model: "default") == .openSource)

        settings.mode = .openSource
        #expect(settings.resolvedDriver(provider: .claudeCode, model: nil) == .openSource)
        settings.mode = .native
        #expect(settings.resolvedDriver(provider: .flowcy, model: nil) == .native)
        settings.isEnabled = false
        #expect(settings.resolvedDriver(provider: .claudeCode, model: nil) == nil)
    }

    @Test("an empty open-source model falls back to the default")
    func emptyOpenSourceModel() throws {
        let data = Data(#"{"isEnabled":true,"mode":"openSource","openSourceModel":""}"#.utf8)
        let settings = try JSONDecoder().decode(AgentComputerUseSettings.self, from: data)
        #expect(settings.openSourceModel == AgentComputerUseSettings.defaultOpenSourceModel)
    }

    @Test("active jobs are interrupted on restore and never pruned")
    func jobRestoreAndPrune() {
        let agentId = UUID()
        let running = AgentJob(agentId: agentId, kind: .subagent, title: "Research", prompt: "Find", status: .running)
        let done = AgentJob(agentId: agentId, kind: .shell, title: "Build", prompt: "make", status: .succeeded, parentNotified: true)
        let restored = AgentJob.restored([running, done])
        #expect(restored[0].status == .interrupted)
        #expect(restored[0].finishedAt != nil)
        #expect(restored[0].parentNotified)
        #expect(restored[1] == done)

        var jobs = (0..<(AgentJob.historyLimit + 5)).map { index in
            AgentJob(agentId: agentId, kind: .shell, title: "\(index)", prompt: "true", status: .succeeded,
                     createdAt: Date(timeIntervalSince1970: TimeInterval(index)))
        }
        jobs.append(AgentJob(agentId: agentId, kind: .subagent, title: "old but active", prompt: "x",
                             status: .queued, createdAt: .distantPast))
        let pruned = AgentJob.pruned(jobs)
        #expect(pruned.count == AgentJob.historyLimit + 1)
        #expect(pruned.contains { $0.title == "old but active" })
        #expect(!pruned.contains { $0.title == "0" })
    }

    @Test("job results keep their ending when trimmed")
    func jobSummaryTrimming() {
        var job = AgentJob(agentId: UUID(), kind: .shell, title: "Logs", prompt: "cat log")
        let long = String(repeating: "a", count: AgentJob.summaryLimit) + "THE END"
        job.finish(.failed, summary: long, error: "exit 1")
        #expect(job.resultSummary?.hasSuffix("THE END") == true)
        #expect(job.resultSummary?.hasPrefix("…") == true)
        #expect(job.status == .failed)
        #expect(job.completionReport.contains(job.id.uuidString))
        #expect(job.completionReport.contains("Error: exit 1"))
    }

    @Test("a profile keeps its pet look and summarizes its role")
    func profileLookAndRole() throws {
        let profile = AgentProfile(
            name: "Scout", petLookId: "cat-buddy",
            personality: "Curious", instructions: "\nResearch libraries and compare options.\nCite sources."
        )
        let decoded = try JSONDecoder().decode(AgentProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded.petLookId == "cat-buddy")
        #expect(decoded.roleSummary == "Research libraries and compare options.")
        #expect(AgentProfile(name: "Bare", personality: "Calm").roleSummary == "Calm")
        #expect(AgentProfile(name: "Empty").roleSummary.isEmpty)
        let legacy = try JSONDecoder().decode(AgentProfile.self, from: Data(#"{"id":"\#(UUID().uuidString)"}"#.utf8))
        #expect(legacy.petLookId == nil)
    }

    @Test("collaboration jobs round trip and report the teammate's reply")
    func collaborationJob() throws {
        let target = UUID()
        var job = AgentJob(
            agentId: UUID(), kind: .collaboration, title: "Compare ORMs", prompt: "Which ORM?",
            targetAgentId: target, targetAgentName: "Scout", hopCount: 1
        )
        let decoded = try JSONDecoder().decode(AgentJob.self, from: JSONEncoder().encode(job))
        #expect(decoded == job)
        #expect(decoded.kind.runsSubagent)
        job.finish(.succeeded, summary: "Use Drizzle.")
        #expect(job.completionReport.contains("[Teammate reply] Scout"))
        #expect(job.completionReport.contains("Reply:\nUse Drizzle."))

        let legacy = try JSONDecoder().decode(
            AgentJob.self,
            from: Data(#"{"id":"\#(UUID().uuidString)","agentId":"\#(UUID().uuidString)","kind":"collaboration"}"#.utf8)
        )
        #expect(legacy.kind == .collaboration)
        #expect(legacy.hopCount == 0)
        #expect(legacy.targetAgentId == nil)
    }

    @Test("teammates appear in the conversation context with the contact tool")
    func teammatesPrompt() {
        let agent = AgentProfile(name: "Atlas")
        let mate = AgentPromptBuilder.TeammateLine(id: UUID(), name: "Scout", summary: "Researches libraries", isBusy: true)
        let prompt = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [], teammates: [mate],
            provider: .codex, model: nil, hasIDETools: true, hasPairedPhone: false
        )
        #expect(prompt.contains("# Your teammates"))
        #expect(prompt.contains("Scout (agent_id: \(mate.id.uuidString)) — Researches libraries [busy]"))
        #expect(prompt.contains("`ide__agent_contact`"))

        let alone = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            provider: .codex, model: nil, hasIDETools: true, hasPairedPhone: false
        )
        #expect(!alone.contains("ide__agent_contact"))
        let subagent = AgentPromptBuilder.context(
            agent: agent, role: .subagent, memory: [], jobs: [], schedules: [], teammates: [mate],
            provider: .codex, model: nil, hasIDETools: true, hasPairedPhone: false
        )
        #expect(!subagent.contains("ide__agent_contact"))

        let names = { (tools: [IDETool]) in tools.map(\.name) }
        #expect(names(IDEToolRegistry.agentHubTools(isConversation: true, notifiesPhone: false, computerUse: nil, hasTeammates: true))
            .contains("ide__agent_contact"))
        #expect(!names(IDEToolRegistry.agentHubTools(isConversation: false, notifiesPhone: false, computerUse: nil, hasTeammates: true))
            .contains("ide__agent_contact"))
        #expect(IDEToolRegistry.agentHubToolNames.contains("ide__agent_contact"))
    }

    @Test("hook choices persist, default to none, and are offered only in the conversation")
    func hookSubscriptions() throws {
        var agent = AgentProfile(name: "Atlas")
        #expect(agent.hookSubscriptions.isEmpty)
        agent.hookSubscriptions = ["thread.created"]
        let data = try JSONEncoder().encode(agent)
        #expect(try JSONDecoder().decode(AgentProfile.self, from: data).hookSubscriptions == ["thread.created"])
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["hookSubscriptions"] = nil
        let older = try JSONDecoder().decode(AgentProfile.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.hookSubscriptions.isEmpty)

        let name = IDEToolRegistry.agentHooksTool.name
        #expect(IDEToolRegistry.agentHubToolNames.contains(name))
        for isConversation in [true, false] {
            let tools = IDEToolRegistry.agentHubTools(isConversation: isConversation, notifiesPhone: false, computerUse: nil)
            #expect(tools.contains { $0.name == name } == isConversation)
        }
    }

    @Test("only existing tasks that move into a done column are completions")
    func taskCompletions() {
        let project = UUID()
        let open = ProjectTask(projectId: project, title: "Open", status: .pending)
        let done = ProjectTask(projectId: project, title: "Done", status: .done)
        let before = TaskBoard(tasks: [open, done])
        var finished = open
        finished.status = .done
        let imported = ProjectTask(projectId: project, title: "Imported", status: .done)
        let completed = TaskBoard(tasks: [finished, done, imported]).completedTasks(since: before)
        #expect(completed.map(\.task.id) == [open.id])
        #expect(completed.map(\.previousStatus) == [.pending])

        // Changing what a column means moves no task.
        var recolumned = before
        recolumned.columns = before.effectiveColumns
        for index in recolumned.columns.indices { recolumned.columns[index].countsAsDone = true }
        #expect(recolumned.completedTasks(since: before).isEmpty)
    }

    @Test("the user's conversation is written like texting; other threads are not")
    func textingStyle() {
        let agent = AgentProfile(name: "Atlas")
        let chat = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            provider: .codex, model: nil, hasIDETools: true, hasPairedPhone: false
        )
        #expect(chat.contains("# How you write"))
        #expect(chat.contains("Your plain reply text is private"))
        #expect(chat.contains("`ide__agent_send_text` sends one chat message, shown as its own bubble."))
        #expect(chat.contains("call `ide__agent_send_text` several times in a row"))
        #expect(chat.contains("Acknowledge the latest user message with `ide__agent_tapback`"))
        let claude = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            provider: .claudeCode, model: nil, hasIDETools: true, hasPairedPhone: false
        )
        #expect(claude.contains("`mcp__rxcode-ide__ide__agent_send_image`"))
        // Without RxCode's tools the agent's reply text is what the user reads.
        let withoutTools = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            provider: .codex, model: nil, hasIDETools: false, hasPairedPhone: false
        )
        #expect(withoutTools.contains("its own chat bubble"))
        #expect(withoutTools.contains("Acknowledge the latest user message with a tapback"))
        #expect(!withoutTools.contains("ide__agent_send_text"))
        let teammateReply = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            provider: .codex, model: nil, hasIDETools: true, hasPairedPhone: false, chatsWithUser: false
        )
        #expect(!teammateReply.contains("# How you write"))
        #expect(!teammateReply.contains("Acknowledge the latest user message with a tapback"))
        let subagent = AgentPromptBuilder.context(
            agent: agent, role: .subagent, memory: [], jobs: [], schedules: [],
            provider: .codex, model: nil, hasIDETools: true, hasPairedPhone: false
        )
        #expect(!subagent.contains("# How you write"))
    }

    @Test("voice replies use agent tools without text delivery instructions")
    func voiceTools() {
        for provider in [AgentProvider.codex, .claudeCode, .localAgent] {
            let voice = AgentPromptBuilder.context(
                agent: AgentProfile(name: "Atlas"), role: .conversation, memory: [], jobs: [], schedules: [],
                provider: provider, model: nil, hasIDETools: true, hasPairedPhone: true, canCallPhone: true,
                forVoiceCall: true
            )
            let prefix = provider == .claudeCode ? "mcp__rxcode-ide__" : ""
            #expect(voice.contains("\(prefix)ide__agent_schedule with action=create"))
            #expect(voice.contains("run_at") && voice.contains("cron"))
            #expect(voice.contains("\(prefix)ide__agent_memory with action=add"))
            #expect(voice.contains("kind=note"))
            #expect(!voice.contains("ide__agent_send_text"))
            #expect(voice.contains("\(prefix)ide__call_user once"))
            #expect(voice.contains("queued callback"))
            #expect(voice.contains("later callback"))
            #expect(!voice.contains("plain reply text is private"))
        }
    }

    @Test("scheduled calls are the only helper exception to reporting through the main agent")
    func scheduledCallTool() {
        let job = AgentJob(agentId: UUID(), kind: .scheduled, title: "Callback", prompt: "Call me")
        let delivery = AgentJob.Delivery(kind: .assignment, text: job.prompt)
        for available in [true, false] {
            let prompt = AgentPromptBuilder.assignmentContext(
                agentName: "Atlas", job: job, delivery: delivery, provider: .claudeCode, canCallPhone: available
            )
            #expect(prompt.contains("`mcp__rxcode-ide__ide__call_user`") == available)
            #expect(prompt.contains("Don't contact the user yourself.") != available)
            let voice = AgentPromptBuilder.context(
                agent: AgentProfile(name: "Atlas"), role: .conversation, memory: [], jobs: [], schedules: [],
                provider: .codex, model: nil, hasIDETools: true, hasPairedPhone: true, canCallPhone: available,
                forVoiceCall: true
            )
            #expect(voice.contains("ide__call_user") == available)
        }
    }

    @Test("the call tool is described only when the conversation can ring a phone")
    func callTool() {
        let agent = AgentProfile(name: "Atlas")
        let canCall = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            provider: .claudeCode, model: nil, hasIDETools: true, hasPairedPhone: true, canCallPhone: true
        )
        #expect(canCall.contains("`mcp__rxcode-ide__ide__call_user`"))
        let cannot = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            provider: .claudeCode, model: nil, hasIDETools: true, hasPairedPhone: true
        )
        #expect(!cannot.contains("ide__call_user"))
        let subagent = AgentPromptBuilder.context(
            agent: agent, role: .subagent, memory: [], jobs: [], schedules: [],
            provider: .claudeCode, model: nil, hasIDETools: true, hasPairedPhone: true, canCallPhone: true
        )
        #expect(!subagent.contains("ide__call_user"))
    }

    @Test("the conversation knows the time and how long the user was away")
    func nowSection() {
        let zone = TimeZone(identifier: "America/New_York")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 15, minute: 40))!
        let text = AgentPromptBuilder.nowSection(now: now, previousUserMessageAt: now.addingTimeInterval(-3 * 86400), timeZone: zone)
        #expect(text.contains("Wednesday, November 25, 2026, around 3 PM (America/New_York)"))
        #expect(text.contains("previous message was 3 days ago"))
        let first = AgentPromptBuilder.nowSection(now: now, previousUserMessageAt: nil, timeZone: zone)
        #expect(first.contains("first message"))
        let inProgress = AgentPromptBuilder.nowSection(now: now, previousUserMessageAt: now.addingTimeInterval(-120), timeZone: zone)
        #expect(!inProgress.contains("previous message"))
        #expect(AgentPromptBuilder.gapDescription(from: now.addingTimeInterval(-7200), to: now) == "about 2 hours ago")
        #expect(AgentPromptBuilder.gapDescription(from: now.addingTimeInterval(-21 * 86400), to: now) == "3 weeks ago")
    }

    @Test("a fresh model session gets the recent conversation replayed within budget")
    func recapOnFreshSession() {
        let agent = AgentProfile(name: "Atlas")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let lines = (0..<40).map { index in
            AgentPromptBuilder.Continuity.Line(
                fromUser: index.isMultiple(of: 2), text: "message \(index) " + String(repeating: "x", count: 600),
                timestamp: start.addingTimeInterval(TimeInterval(index * 60))
            )
        }
        let prompt = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            continuity: .init(previousUserMessageAt: lines[38].timestamp, recap: lines),
            provider: .codex, model: nil, hasIDETools: false, hasPairedPhone: false, now: start.addingTimeInterval(3000)
        )
        #expect(prompt.contains("# Earlier in this conversation"))
        #expect(prompt.contains("message 39"))
        #expect(!prompt.contains("message 0 "))
        #expect(prompt.contains("(Older messages are not shown.)"))
        #expect(prompt.contains("one ongoing conversation that never starts over"))
        let section = AgentPromptBuilder.recapSection(lines) ?? ""
        #expect(section.count < AgentPromptBuilder.recapCharacterBudget + 600)
        #expect(section.range(of: "message 38")!.lowerBound < section.range(of: "message 39")!.lowerBound)

        let resumed = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [], jobs: [], schedules: [],
            continuity: .init(previousUserMessageAt: nil, recap: []),
            provider: .codex, model: nil, hasIDETools: false, hasPairedPhone: false
        )
        #expect(!resumed.contains("Earlier in this conversation"))
        let subagent = AgentPromptBuilder.context(
            agent: agent, role: .subagent, memory: [], jobs: [], schedules: [],
            provider: .codex, model: nil, hasIDETools: false, hasPairedPhone: false
        )
        #expect(!subagent.contains("# Now"))
    }

    @Test("memory is pruned per agent, newest first")
    func memoryPruning() {
        let a = UUID(), b = UUID()
        var notes = (0..<(AgentMemoryNote.perAgentLimit + 3)).map { index in
            AgentMemoryNote(agentId: a, content: "a\(index)", updatedAt: Date(timeIntervalSince1970: TimeInterval(index)))
        }
        notes.append(AgentMemoryNote(agentId: b, content: "b"))
        let pruned = AgentMemoryNote.pruned(notes)
        #expect(pruned.filter { $0.agentId == a }.count == AgentMemoryNote.perAgentLimit)
        #expect(pruned.contains { $0.agentId == b })
        #expect(!pruned.contains { $0.content == "a0" })
    }

    @Test("conversation context carries identity, memory, jobs, schedules and tools")
    func conversationPrompt() {
        let agent = AgentProfile(
            name: "Atlas", tone: .concise, personality: "Calls the user captain.",
            instructions: "Watch my inbox.",
            computerUse: AgentComputerUseSettings(isEnabled: true, mode: .automatic)
        )
        let note = AgentMemoryNote(agentId: agent.id, content: "Prefers metric units", kind: .preference)
        let job = AgentJob(agentId: agent.id, kind: .subagent, title: "Flight search", prompt: "Find flights", status: .running)
        let finished = AgentJob(agentId: agent.id, kind: .shell, title: "Old build", prompt: "make", status: .succeeded)
        let schedule = AgentPromptBuilder.ScheduleLine(id: UUID(), name: "Morning brief", schedule: "0 8 * * *",
                                                       isEnabled: true, nextRun: .now.addingTimeInterval(3600))
        let prompt = AgentPromptBuilder.context(
            agent: agent, role: .conversation, memory: [note], jobs: [job, finished], schedules: [schedule],
            provider: .claudeCode, model: "claude-opus-5-5", hasIDETools: true, hasPairedPhone: true
        )
        #expect(prompt.contains("You are Atlas"))
        #expect(prompt.contains("Calls the user captain."))
        #expect(prompt.contains("Watch my inbox."))
        #expect(prompt.contains("Prefers metric units"))
        #expect(prompt.contains("Flight search"))
        #expect(!prompt.contains("Old build"))
        #expect(prompt.contains("Morning brief"))
        #expect(prompt.contains("mcp__rxcode-ide__ide__agent_rename"))
        #expect(prompt.contains("mcp__rxcode-ide__ide__agent_spawn_subagent"))
        #expect(prompt.contains("mcp__rxcode-ide__ide__agent_notify_user"))
        #expect(!prompt.contains("mcp__rxcode-ide__ide__computer_screenshot"))
        #expect(!prompt.contains("ide__computer_delegate"))
    }

    @Test("subagent context omits spawn tools, and text-only models delegate GUI work")
    func subagentPrompt() {
        let agent = AgentProfile(name: "Atlas",
                                 computerUse: AgentComputerUseSettings(isEnabled: true, mode: .automatic),
                                 notifiesPhone: false)
        let prompt = AgentPromptBuilder.context(
            agent: agent, role: .subagent, memory: [], jobs: [], schedules: [],
            provider: .localAgent, model: "mlx-community/Qwen3-8B", hasIDETools: true, hasPairedPhone: true
        )
        #expect(prompt.contains("subagent of Atlas"))
        #expect(prompt.contains("ide__agent_memory"))
        #expect(!prompt.contains("ide__agent_rename"))
        #expect(!prompt.contains("ide__agent_spawn_subagent"))
        #expect(!prompt.contains("ide__agent_notify_user"))
        #expect(prompt.contains("`ide__computer_delegate`"))
        #expect(!prompt.contains("mcp__rxcode-ide__"))
    }

    @Test("memory context respects its character budget")
    func memoryBudget() {
        let agentId = UUID()
        let notes = (0..<400).map { AgentMemoryNote(agentId: agentId, content: String(repeating: "x", count: 100) + "\($0)") }
        let section = AgentPromptBuilder.memorySection(notes) ?? ""
        #expect(section.count < AgentPromptBuilder.memoryCharacterBudget + 600)
        #expect(section.contains("older notes are not shown"))
    }

    @Test("remote keys parse combinations and reject unknown names")
    func remoteKeyParsing() {
        #expect(RemoteKey.parse("return")?.code == 0x24)
        let tab = RemoteKey.parse("Cmd+Shift+T")
        #expect(tab?.code == 0x11)
        #expect(tab?.modifiers == ["command", "shift"])
        #expect(RemoteKey.parse("ctrl+esc")?.modifiers == ["control"])
        #expect(RemoteKey.parse("cmd++")?.code == 0x18)
        #expect(RemoteKey.parse("hyper+a") == nil)
        #expect(RemoteKey.parse("cmd+nope") == nil)
    }

    @Test("control is never allowed without viewing")
    func remoteAccessPolicy() throws {
        #expect(!AgentRemoteAccessPolicy(allowsViewing: false, allowsControl: true).allowsControl)
        let data = Data(#"{"allowsViewing":false,"allowsControl":true}"#.utf8)
        #expect(try !JSONDecoder().decode(AgentRemoteAccessPolicy.self, from: data).allowsControl)
        #expect(try JSONDecoder().decode(AgentRemoteAccessPolicy.self, from: Data("{}".utf8)) == AgentRemoteAccessPolicy())
    }

    @Test("schedules keep their owning agent across encoding")
    func scheduleOwnership() throws {
        var task = ScheduledTask(name: "Brief", prompt: "Summarize", cronExpression: "0 8 * * *")
        task.agentId = UUID()
        let decoded = try JSONDecoder().decode(ScheduledTask.self, from: JSONEncoder().encode(task))
        #expect(decoded.agentId == task.agentId)
        let legacy = try JSONDecoder().decode(ScheduledTask.self, from: Data(#"{"id":"\#(UUID().uuidString)"}"#.utf8))
        #expect(legacy.agentId == nil)
    }

    @Test("the agents route hosts a chat; the legacy scheduled route does not")
    func routeHostsChat() throws {
        #expect(GeneralRoute.agents.hostsChat)
        let legacy = try JSONDecoder().decode(GeneralRoute.self, from: Data(#""chat""#.utf8))
        #expect(legacy == .agents)
        #expect(!GeneralRoute.scheduled.hostsChat)
        #expect(!GeneralRoute.tasks.hostsChat)
    }
}

extension AgentHubModelTests {
    @Test("a batch survives restart and closes after 350 ms idle or 1.5 seconds total")
    func intakeDeadline() throws {
        let start = Date(timeIntervalSince1970: 1000)
        func message(_ second: TimeInterval) -> AgentMessageBatch.Message {
            .init(id: UUID(), prompt: "Message \(second)", text: "Message \(second)", receivedAt: start.addingTimeInterval(second))
        }
        var batch = AgentMessageBatch(agentId: UUID(), sessionId: "main", first: message(0))
        #expect(batch.cutoff == start.addingTimeInterval(0.35))
        let atQuietDeadline = batch.append(message(0.35))
        #expect(!atQuietDeadline)
        for index in 1...5 {
            let appended = batch.append(message(Double(index) * 0.25))
            #expect(appended)
        }
        let restored = try JSONDecoder().decode(AgentMessageBatch.self, from: JSONEncoder().encode(batch))
        #expect(restored.messages.map(\.id) == batch.messages.map(\.id))
        #expect(restored.cutoff == start.addingTimeInterval(1.5))
        let atMaximumDelay = batch.append(message(1.5))
        #expect(!atMaximumDelay)
    }
}
