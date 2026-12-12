import Foundation
import RxCodeCore

extension AppState {
    func openThreadInInspector(_ id: String, paneID: UUID? = nil, in window: WindowState) {
        window.inspectorLayout.tabs.open(.thread(resolveCurrentSessionId(id)), in: paneID)
        window.inspectorExpanded = false
        showRightSidebar = true
    }

    func openWorkspaceConversations(in window: WindowState) {
        openConversation(.workspaceHistory, in: window)
    }

    func startWorkspaceChat(localModelID: String? = nil, in window: WindowState) {
        openConversation(.newWorkspaceChat(localModelID: localModelID), in: window)
    }

    func selectSession(id: String, inAgents: Bool = false, in window: WindowState) {
        openConversation(.thread(id: id, inAgents: inAgents), in: window)
    }

    func openConversation(_ request: ConversationRequest, in window: WindowState) {
        guard window.isInitialized else {
            window.pendingConversationRequest = request
            return
        }
        switch request {
        case .workspaceHistory:
            window.cancelSessionSwitchTask()
            if !window.showsWorkspaceConversation || window.selectedProject == nil {
                selectProject(globalChatProject, in: window)
            }
            showWorkspaceConversation(in: window)
        case .newWorkspaceChat(let modelID):
            window.cancelSessionSwitchTask()
            if window.selectedProject?.isGlobalChat == true {
                beginNewChat(in: window)
            } else {
                selectProject(globalChatProject, in: window)
            }
            if let modelID {
                window.sessionAgentProvider = .localAgent
                window.sessionModel = modelID
            }
            showWorkspaceConversation(in: window)
        case .thread(let id, let projectID, let inAgents):
            openSavedConversation(id: resolveCurrentSessionId(id), projectID: projectID, inAgents: inAgents, in: window)
        }
    }

    func showWorkspaceConversation(in window: WindowState) {
        window.agentHubEntryRequested = false
        window.showsWorkspaceConversation = true
        window.generalRoute = .agents
        window.requestInputFocus = true
    }

    private func openSavedConversation(id: String, projectID: UUID?, inAgents: Bool, in window: WindowState) {
        guard let summary = allSessionSummaries.first(where: { $0.id == id }),
              projectID == nil || projectID == summary.projectId,
              let project = sessionProject(id: summary.projectId) else {
            window.cancelSessionSwitchTask()
            showUnavailableConversation(in: window)
            return
        }
        let inBenchmark = summary.benchmarkID != nil && window.selectedProject?.id == project.id
            && window.generalRoute?.hostsChat != false
            && allSessionSummaries.first { $0.id == window.currentSessionId }?.benchmarkID == summary.benchmarkID
        let opening = ConversationOpening.loading(id: id, projectID: projectID, inAgents: inAgents, inBenchmark: inBenchmark)
        if window.conversationOpening == opening { return }
        window.cancelSessionSwitchTask()

        // Resolve the debate before publishing the selection. A plan's transcript
        // contains only the goal and older copies can be missing the Plan label.
        let sourcePlan = codingPlanSource(for: id, thread: threadStore.fetch(id: id), label: summary.threadLabel)
        if window.currentSessionId == id, window.selectedProject?.id == project.id {
            markCompletionRead(for: id)
            revealConversation(project, inAgents: inAgents, in: window)
            return
        }
        if sourcePlan != nil {
            // nil would start a background transcript load in switchToSession.
            applyConversation(summary.makeSession(), messages: [], project: project, inAgents: inAgents, in: window)
            return
        }
        if hasLiveConversation(id) {
            applyConversation(summary.makeSession(), project: project, inAgents: inAgents, in: window)
            return
        }

        // Keep the old context until the new transcript resolves. In particular,
        // a quick selection of another repository cannot redirect this load.
        window.conversationOpening = opening
        window.setSessionSwitchTask(Task { [weak self, weak window] in
            guard let self, let window, !Task.isCancelled else { return }
            let full = await persistence.loadFullSession(summary: summary, cwd: summary.worktreePath ?? project.path)
            guard !Task.isCancelled, window.conversationOpening == opening else { return }
            window.finishSessionSwitchTask()
            let currentID = resolveCurrentSessionId(id)
            if currentID != id {
                openSavedConversation(id: currentID, projectID: projectID, inAgents: inAgents, in: window)
                return
            }
            guard let current = allSessionSummaries.first(where: { $0.id == id && $0.projectId == project.id }),
                  let currentProject = sessionProject(id: project.id),
                  full != nil || hasLiveConversation(id) else {
                if inBenchmark {
                    window.conversationOpening = .benchmarkMemberUnavailable
                } else {
                    showUnavailableConversation(in: window)
                }
                return
            }
            applyConversation(current.makeSession(), messages: full?.messages, project: currentProject,
                              inAgents: inAgents, in: window)
        })
    }

    private func hasLiveConversation(_ id: String) -> Bool {
        guard let state = sessionStates[id] else { return false }
        return state.isStreaming || !state.messages.isEmpty
    }

    private func applyConversation(
        _ session: ChatSession, messages: [ChatMessage]? = nil, project: Project, inAgents: Bool, in window: WindowState
    ) {
        let cachedMessages = sessionStates[session.id]?.messages
        if window.isInspectorThread {
            window.selectedProject = project
            window.draftQueues[session.id] = threadStore.loadQueue(sessionKey: session.id)
            switchToSession(session, messages: messages ?? cachedMessages, in: window)
            window.requestInputFocus = true
            return
        }
        selectProject(project, in: window)
        switchToSession(session, messages: messages ?? cachedMessages, in: window)
        revealConversation(project, inAgents: inAgents, in: window)
        Task { await didSwitchToSession(session) }
    }

    private func revealConversation(_ project: Project, inAgents: Bool, in window: WindowState) {
        if inAgents || project.isGlobalChat {
            showWorkspaceConversation(in: window)
        } else {
            window.showsWorkspaceConversation = false
            window.generalRoute = chatRoute(for: project)
            window.requestInputFocus = true
        }
    }

    private func showUnavailableConversation(in window: WindowState) {
        showWorkspaceConversation(in: window)
        window.conversationOpening = .unavailable
        window.requestInputFocus = false
    }
}
