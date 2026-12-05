#if DEBUG
import AppKit
import RxCodeCore
import UserNotifications

extension AppState {
    func openRecordingDocument(_ name: String) {
        if let root = reminderRecordingTake?.root { NSWorkspace.shared.open(root.appending(path: name)) }
    }

    func showRecordingReminders() async {
        guard let take = reminderRecordingTake else { return }
        let center = UNUserNotificationCenter.current()
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                throw RecordingError("Allow notifications for the recording app in System Settings to film the reminder banners.")
            }
            let alerts = try await take.alerts()
            for (index, title) in alerts.enumerated() {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = "Review the release checklist."
                content.sound = .default
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1 + Double(index) * 2.5, repeats: false)
                try await center.add(UNNotificationRequest(identifier: "recording-reminder-\(index)", content: content, trigger: trigger))
            }
        } catch { NSAlert(error: error).runModal() }
    }

    func prepareReminderRecording() async throws {
        let root = activeWorkspace.storageURL.appending(path: "Reminder Release", directoryHint: .isDirectory)
        let take = ReminderRecordingTake(root: root)
        installReminderRecording(take)
        guard let runner = Bundle.main.url(forResource: "ReminderReleaseTests", withExtension: "txt") else {
            throw RecordingError("The recording build is missing its release test runner.")
        }
        let args = ProcessInfo.processInfo.arguments
        if try await take.prepare(reset: args.contains("--reset-reminder-take"),
                                  control: args.contains("--passing-control"), runner: runner) {
            try await seedReminderRecording(take)
            try await take.finishReset()
            let alerts = ["recording-reminder-0", "recording-reminder-1"]
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: alerts)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: alerts)
        }
    }

    func installReminderRecording(_ take: ReminderRecordingTake) {
        reminderRecordingTake = take
        for provider in AgentProvider.allCases {
            agentBackendOverrides[provider] = RecordingAgentBackend(provider: provider, take: take) { [weak self] reply in
                guard let self else { throw CancellationError() }
                if let briefing = reply.briefing { updateReminderBriefing(briefing) }
                switch reply.effect {
                case .none: break
                case .contact:
                    let thread = ReminderRecording.monitorThread
                    guard !voiceCallTools(forSession: thread).isEmpty else {
                        sendInsteadOfCalling(ReminderRecording.question, sessionKey: thread)
                        try await take.record("contact", thread: thread, detail: "Requested notification. No enabled phone for this conversation.")
                        return
                    }
                    let result = try await ideHandleToolCall(name: IDEToolRegistry.callUserTool.name,
                                                             arguments: .object(["message": .string(ReminderRecording.question)]),
                                                             sessionKey: thread)
                    try await take.record("contact", thread: thread, detail: String(describing: result))
                case .dispatch:
                    // The monitor sends an ordinary message. Only the worker's own turn edits the file.
                    let result = try await sendCrossProject(projectId: ReminderRecording.project, threadId: ReminderRecording.repairThread,
                                                            prompt: ReminderRecording.instruction, waitForResponse: false)
                    if let error = result.error { throw RecordingError(error) }
                }
            }
        }
    }

    func seedReminderRecording(_ take: ReminderRecordingTake) async throws {
        let fixture = ReminderRecording.self
        let project = Project(id: fixture.project, name: "Reminder Release", path: take.root.path)
        var projects = await persistence.loadProjects()
        projects.removeAll { $0.id == project.id }
        try await persistence.saveProjects([project] + projects)
        let claude = TaskAgentConfig(provider: .claudeCode, model: Self.availableClaudeModels.first?.id)
        let codex = TaskAgentConfig(provider: .codex, model: Self.availableCodexModels(codexModels).first?.id)
        let local = TaskAgentConfig(provider: .localAgent, model: localModels.installed.first?.id ?? "recording-local")
        let cards = [
            ProjectTask(id: fixture.releaseCard, projectId: project.id, title: "Check release tests", agent: codex,
                        sessionKey: fixture.releaseThread, sortIndex: 1),
            ProjectTask(id: fixture.repairCard, projectId: project.id, title: fixture.title,
                        tags: ["Reminder"], agent: claude, sessionKey: fixture.repairThread, sortIndex: 2),
            ProjectTask(id: fixture.helpCard, projectId: project.id, title: "Draft help text", agent: local,
                        sessionKey: fixture.helpThread, sortIndex: 3)
        ]
        let board = TaskBoard(tasks: cards, savedViews: [.defaultView], labels: [TaskLabel(name: "Reminder", colorHex: "#B97719")])
        try await persistence.saveTaskBoard(board, projectId: project.id)
        let monitor = AgentProfile(id: fixture.monitor, subagentProjectId: fixture.helpers, name: "Release monitor",
                                   symbol: "bell", voiceMode: .localPipeline,
                                   instructions: "Watch the reminder test and ask before repairing it.", agent: codex,
                                   workingDirectory: project.path, primarySessionId: fixture.monitorThread)
        var hub = await agentHubStore.load()
        hub.agents.removeAll { $0.id == monitor.id }
        hub.agents.append(monitor)
        hub.jobs.removeAll { $0.agentId == monitor.id }
        hub.messages.removeAll { $0.agentId == monitor.id }
        try await agentHubStore.save(hub)

        let seeds = cards.map { ($0.sessionKey!, project.id, $0.title, $0.agent) } +
            [(fixture.monitorThread, monitor.id, "Release monitor", codex)]
        for (id, owner, title, agent) in seeds {
            threadStore.delete(id: id)
            let session = ChatSession(id: id, projectId: owner, title: title, agentProvider: agent.provider ?? .claudeCode,
                                      model: agent.model, origin: .legacyRxCode, worktreeBranch: "main", skipHooks: true)
            try await persistence.saveSession(session, persistTitle: true)
            threadStore.upsert(session.summary)
        }
        _ = try threadStore.deleteBranchBriefing(projectId: project.id, branch: "main")
        updateReminderBriefing("Waiting for the release test.")
        let spec = MCPServerSpec(name: "release-tests", command: "/usr/bin/python3",
                                 args: ["-I", "-B", take.root.appending(path: "release_tests.py").path, "--stdio"])
        try await mcp.add(spec: spec, scope: .local, projectPath: project.path)
        try await mcp.setToolAccess(name: spec.name, ["testReminderFiresOnce": .information])
        try await marketplace.seedReminderTestingSkill()
    }

    private func updateReminderBriefing(_ text: String) {
        threadStore.upsertBranchBriefing(projectId: ReminderRecording.project, branch: "main",
                                         briefing: "## " + ReminderRecording.title + "\n\n" + text)
        threadStore.upsertThreadSummary(sessionId: ReminderRecording.repairThread, projectId: ReminderRecording.project,
                                        branch: "main", title: ReminderRecording.title, summary: text)
        threadSummaryRevision &+= 1
        branchBriefingRevision &+= 1
        scheduleMobileSnapshotBroadcast()
    }
}
#endif
