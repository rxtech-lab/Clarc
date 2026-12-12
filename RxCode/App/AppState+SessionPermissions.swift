import Foundation
import RxCodeCore

extension AppState {
    func projectID(forPromptSession sessionKey: String) -> UUID? {
        let sessionID = resolveCurrentSessionId(sessionKey)
        return allSessionSummaries.first { resolveCurrentSessionId($0.id) == sessionID }?.projectId
            ?? registeredWindows().first {
                resolveCurrentSessionId($0.currentSessionId ?? $0.newSessionKey) == sessionID
            }?.selectedProject?.id
    }

    func queuePermissionRequest(_ request: PermissionRequest) {
        var request = request
        // A subagent's prompt also shows in its main agent's conversation.
        request.relaySessionId = helperPromptRelay(forSession: request.sessionId)?.conversation
        if CodingPlanQuestions.owns(request.id) {
            // A stopped turn may already have withdrawn this queued notification.
            guard let id = request.sessionId.flatMap(UUID.init(uuidString:)),
                  codingPlanRooms[id]?.questions?.isPending(request.id) == true else { return }
        }
        mobilePendingRequests[request.id] = request
        let sessionID = request.sessionId.map(resolveCurrentSessionId)
        let isQuestion = request.toolName == "AskUserQuestion"
        for window in registeredWindows() {
            window.pendingPermissions.removeAll { $0.id == request.id }
            window.pendingPermissions.append(request)
            if isQuestion, window.presentedPermissionId == nil,
               sessionID != nil, request.isShown(inSession: window.currentSessionId) {
                window.presentedPermissionId = request.id
            }
        }

        if let sessionID { broadcastMobileSessionStatus(sessionID: sessionID) }
        if isQuestion {
            broadcastMobileQuestionQueue()
        } else {
            broadcastMobileConfirmationQueue()
        }
        // An assigned turn's prompt goes to its main agent first.
        if assignmentNeedsUser(promptID: request.id, sessionKey: sessionID, title: request.toolName, isQuestion: isQuestion) { return }
        let projectID = sessionID.flatMap(self.projectID(forPromptSession:))
        let projectName = projectID.flatMap { sessionProject(id: $0)?.name }
        Task {
            if isQuestion {
                await hookManager.dispatchQuestionAsk(QuestionAskPayload(
                    toolUseId: request.id, sessionId: sessionID, projectId: projectID, projectName: projectName
                ))
            } else {
                await hookManager.dispatchPermissionAsk(PermissionAskPayload(
                    toolUseId: request.id, toolName: request.toolName, sessionId: sessionID,
                    projectId: projectID, projectName: projectName
                ))
            }
        }
    }

    func conversationPermissionMode(_ mode: PermissionMode, in window: WindowState) -> PermissionMode {
        if let project = window.selectedProject, agentProfile(id: project.id) != nil { return .auto }
        return mode
    }

    /// Persists the selection and forwards it to any active permission handler.
    func setSessionPermissionMode(_ mode: PermissionMode, in window: WindowState) {
        let mode = conversationPermissionMode(mode, in: window)
        window.sessionPermissionMode = mode
        let key = window.currentSessionId.map(resolveCurrentSessionId) ?? window.newSessionKey
        updateState(key) { $0.permissionMode = mode }
        if let index = allSessionSummaries.firstIndex(where: { $0.id == key }) {
            allSessionSummaries[index].permissionMode = mode
            threadStore.upsert(allSessionSummaries[index])
        }
        for otherWindow in registeredWindows() where otherWindow.currentSessionId.map(resolveCurrentSessionId) == key {
            otherWindow.sessionPermissionMode = mode
        }
        if let streamId = sessionStates[key]?.activeStreamId {
            Task {
                let currentKey = resolveCurrentSessionId(key)
                guard sessionStates[currentKey]?.activeStreamId == streamId,
                      sessionStates[currentKey]?.permissionMode == mode else { return }
                let provider = sessionStates[currentKey]?.agentProvider ?? effectiveModelSelection(in: window).provider
                let resolved = await backend(for: provider, streamID: streamId).updatePermissionMode(streamId: backendStreamID(streamId), mode: mode)
                clearAutoResolvedPermissions(resolved)
            }
        }
        reregisterPermissionMode(in: window)
    }

    /// Toggles the boolean plan-mode flag for the active session. The CLI's permission mode
    /// is still computed from the dropdown when plan-mode is off; when on, `.plan` is forced
    /// for the CLI invocation regardless of dropdown selection (see `send(...)`).
    /// Used by the plan pill for an existing backend planning turn.
    func toggleSessionPlanMode(in window: WindowState) {
        let key = window.currentSessionId ?? window.newSessionKey
        let next = !(sessionStates[key]?.planMode ?? window.sessionPlanMode)
        window.sessionPlanMode = next
        updateState(key) { $0.planMode = next }
        reregisterPermissionMode(in: window)
    }

    /// Tell the PermissionServer the latest effective permission mode for the live CLI session,
    /// if any. This is what makes mid-conversation mode changes (Ask → Auto, plan toggle, etc.)
    /// affect the very next tool call without restarting the stream.
    func reregisterPermissionMode(in window: WindowState) {
        guard let threadID = window.currentSessionId.map(resolveCurrentSessionId),
              let projectPath = window.selectedProject?.path else { return }
        // Use the dropdown value (ignore plan toggle) so an explicit Auto choice
        // continues to auto-approve hook-matched tools while plan mode is on.
        // The plan toggle only affects the CLI `--permission-mode` flag, not the
        // hook auto-approve policy. ExitPlanMode is always exempt from auto-approve
        // (see PermissionServer.autoApproveReason).
        let hookSessionMode = conversationPermissionMode(
            sessionStates[threadID]?.permissionMode ?? window.sessionPermissionMode ?? permissionMode, in: window
        )
        let provider = sessionStates[threadID]?.agentProvider ?? effectiveModelSelection(in: window).provider
        let sid = resumeSessionId(for: provider, threadId: threadID) ?? threadID
        Task {
            if let currentMode = sessionStates[resolveCurrentSessionId(threadID)]?.permissionMode,
               currentMode != hookSessionMode { return }
            await permission.registerSession(sid: sid, projectKey: projectPath, mode: hookSessionMode)
        }
    }
}
