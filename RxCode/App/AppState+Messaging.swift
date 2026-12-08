import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    func deleteGeneration(sessionID: String, messageID: UUID) async throws {
        guard let state = sessionStates[sessionID], !state.isStreaming,
              state.agentProvider == .localAgent,
              let summary = allSessionSummaries.first(where: { $0.id == sessionID }),
              let project = projects.first(where: { $0.id == summary.projectId }),
              var session = await persistence.loadFullSession(summary: summary, cwd: project.path) else {
            throw CocoaError(.userCancelled)
        }
        guard let current = sessionStates[sessionID], !current.isStreaming,
              let start = current.messages.firstIndex(where: { $0.id == messageID && $0.role == .user }) else {
            throw CocoaError(.userCancelled)
        }
        let end = current.messages[(start + 1)...].firstIndex(where: { $0.role == .user }) ?? current.messages.endIndex
        let removedIDs = Set(current.messages[start..<end].map(\.id))
        session.messages = current.messages.filter { !removedIDs.contains($0.id) }
        // Save even an empty transcript, so deleting the last take survives relaunch.
        try await persistence.saveSession(session)
        updateState(sessionID) { $0.messages.removeAll { removedIDs.contains($0.id) } }
        if let index = allSessionSummaries.firstIndex(where: { $0.id == sessionID }) {
            allSessionSummaries[index] = session.summary
        }
        threadStore.upsert(session.summary)
        await searchService.indexThread(session)
    }

    // MARK: - Edit & Resend

    func editAndResend(messageId: UUID, newContent: String, in window: WindowState) async {
        let key = window.currentSessionId ?? window.newSessionKey
        var snapshot = sessionStates[key]?.messages ?? []
        guard let index = snapshot.firstIndex(where: { $0.id == messageId }),
              snapshot[index].role == .user else { return }

        let trimmed = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isStreaming(in: window) {
            // Interrupting to resend an edited message — a new turn starts
            // immediately, so don't fire the session-stop hooks.
            await cancelStreaming(in: window, fireStopHooks: false)
        }

        snapshot.removeSubrange((index + 1)...)
        snapshot[index].content = trimmed

        window.currentSessionId = nil
        sessionStates.removeValue(forKey: window.newSessionKey)
        await sendPrompt(trimmed, skipAppendingUserMessage: true, initialMessages: snapshot, in: window)
    }

    // MARK: - Send Message

    func send(in window: WindowState) async {
        let prompt = window.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentAttachments = window.attachments
        guard !prompt.isEmpty || !currentAttachments.isEmpty else { return }

        // S2: warn (in logs) if another process touched the same jsonl very
        // recently — likely a `claude` running in the terminal on the same
        // session. We don't block, but the operator can spot it after the fact.
        if effectiveModelSelection(in: window).provider == .claudeCode,
           let sid = window.currentSessionId,
           let cwd = window.selectedProject?.path,
           cliStore.detectExternalActivity(sid: sid, cwd: cwd, withinSeconds: 5)
        {
            logger.warning("Session \(sid, privacy: .public) jsonl was modified within 5s — another claude process may be active")
        }

        if currentAttachments.isEmpty, await handleNativeSlashCommand(prompt, in: window) {
            window.inputText = ""
            return
        }

        window.inputText = ""
        window.draftTexts.removeValue(forKey: draftKey(for: window))
        window.attachments = []

        // The ongoing conversation has one intake for this Mac and every phone.
        if let agent = window.selectedProject.flatMap({ agentProfile(id: $0.id) }),
           window.currentSessionId.map(resolveCurrentSessionId) == agentConversationSummary(agent)?.id {
            do {
                // Pasted images stay on disk until the agent has read them.
                let files = currentAttachments
                let session = try await receiveAgentMessage(agent.id, text: prompt) {
                    AttachmentFactory.resolvingClipboardImages(files).resolved
                }
                if window.selectedProject?.id == agent.id, window.currentSessionId == nil { window.currentSessionId = session }
            } catch {
                handleError(error, in: window)
            }
            return
        }

        let (resolvedAttachments, tempFilePaths) = AttachmentFactory.resolvingClipboardImages(currentAttachments)
        let fullPrompt = buildPromptWithAttachments(prompt, attachments: resolvedAttachments)

        await sendPrompt(fullPrompt, displayText: prompt, attachments: resolvedAttachments,
                         tempFilePaths: tempFilePaths, useProjectEffortForNewChat: true,
                         deliverToActiveTurn: window.generalRoute == .agents, in: window)
    }

    /// Slash commands handled natively. Returns true if handled.
    func handleNativeSlashCommand(_ text: String, in window: WindowState) async -> Bool {
        guard text.hasPrefix("/") else { return false }
        let parts = text.split(separator: " ", maxSplits: 1)
        let command = parts.first.map { String($0.dropFirst()) } ?? ""

        switch command {
        case "plan":
            window.chatCreationIntent = ChatCreationIntent(.plan, sessionID: window.currentSessionId, goal: parts.dropFirst().first.map(String.init) ?? "")
            return true
        case "clear":
            startNewChat(in: window)
            return true
        case "model":
            if let project = window.selectedProject, agentProfile(id: project.id) != nil {
                window.errorMessage = String(localized: "Change this agent’s model in Edit Agent.")
                window.showError = true
                return true
            }
            if parts.count > 1 {
                let arg = String(parts[1]).trimmingCharacters(in: .whitespaces).lowercased()
                let flattened = availableAgentModelSections(in: window).flatMap(\.models)
                let matched = flattened.first { $0.key.lowercased() == arg }
                    ?? flattened.first { $0.id.lowercased() == arg }
                    ?? flattened.first { arg.contains($0.id.lowercased()) }
                setSessionModel(matched?.id ?? arg, provider: matched?.provider, in: window)
            } else {
                window.showModelPicker = true
            }
            return true
        case "effort":
            if parts.count > 1 {
                let arg = String(parts[1]).trimmingCharacters(in: .whitespaces).lowercased()
                if arg == "auto" {
                    setSessionEffort(nil, in: window)
                } else {
                    let selection = effectiveModelSelection(in: window)
                    let projectId = window.selectedProject?.id
                    let sessionId = window.currentSessionId
                    // This command can run before the picker has loaded levels.
                    await loadReasoningLevels(for: selection.provider)
                    guard window.selectedProject?.id == projectId,
                          window.currentSessionId == sessionId,
                          effectiveModelSelection(in: window) == selection else { return true }
                    let levels = reasoningLevels(for: selection.provider, model: selection.model)
                    if levels.contains(where: { $0.id == arg }) {
                        setSessionEffort(arg, in: window)
                    } else {
                        updateSessionEffort(nil, in: window)
                    }
                }
            } else {
                window.showEffortPicker = true
            }
            return true
        default:
            return false
        }
    }

    // MARK: - Send Slash Command

    func sendSlashCommand(_ command: String, in window: WindowState) async {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        if await handleNativeSlashCommand(trimmed, in: window) { return }

        let baseName = trimmed.split(separator: " ", maxSplits: 1)
            .first.map { String($0.dropFirst()) } ?? ""

        let isInteractive = SlashCommandRegistry.commands
            .first { $0.name == baseName }?.isInteractive ?? false

        if isInteractive {
            await sendInteractiveCommand(trimmed, in: window)
        } else {
            await sendPrompt(trimmed, useProjectEffortForNewChat: true, in: window)
        }
    }

    func sendInteractiveCommand(_ command: String, in window: WindowState) async {
        let title = command.trimmingCharacters(in: .whitespaces)
        await launchTerminal(title: title, initialCommand: command, in: window)
    }

    func runTerminalCommand(_ command: String, in window: WindowState) async {
        let title = command.trimmingCharacters(in: .whitespaces)
        await launchTerminal(title: title, initialCommand: command, rawShell: true, in: window)
    }

    func openTerminal(in window: WindowState) async {
        if showRightSidebar, window.inspectorMode == .inspector, window.inspectorLayout.tools.selectedTab?.tool == .terminal {
            showRightSidebar = false
        } else {
            window.inspectorTab = .terminal
            showRightSidebar = true
        }
    }

    func launchTerminal(
        title: String,
        initialCommand: String? = nil,
        reportToChat: Bool = true,
        rawShell: Bool = false,
        in window: WindowState
    ) async {
        guard let project = window.selectedProject else {
            handleError(AppError.noProjectSelected, in: window)
            return
        }

        let arguments: [String]
        if rawShell {
            arguments = ["-il"]
        } else {
            guard let binary = await claude.findClaudeBinary() else {
                handleError(AppError.claudeNotInstalled, in: window)
                return
            }
            arguments = ["-ilc", binary]
        }

        window.interactiveTerminal = InteractiveTerminalState(
            title: title,
            executable: "/bin/zsh",
            arguments: arguments,
            currentDirectory: project.path,
            initialCommand: initialCommand,
            reportToChat: reportToChat
        )
    }

    func dismissInteractiveTerminal(exitCode: Int32, in window: WindowState) {
        guard let terminal = window.interactiveTerminal else { return }
        window.interactiveTerminal = nil

        guard terminal.reportToChat else { return }

        let key = window.currentSessionId ?? window.newSessionKey
        let wasFirstUserMessage = (sessionStates[key]?.messages.filter { $0.role == .user }.count ?? 0) == 0
        updateState(key) { state in
            state.messages.append(ChatMessage(role: .user, content: terminal.title))
            let result = exitCode == 0 ? "Done" : "exit code: \(exitCode)"
            let toolCall = ToolCall(
                id: UUID().uuidString,
                name: InteractiveTerminalState.toolName,
                input: ["command": .string(terminal.title)],
                result: result,
                isError: exitCode != 0
            )
            state.messages.append(ChatMessage(role: .assistant, blocks: [.toolCall(toolCall)]))
        }
        if wasFirstUserMessage, !(sessionStates[key]?.titleGenerationTriggered ?? false) {
            updateState(key) { $0.titleGenerationTriggered = true }
            Task { [weak self] in
                guard let self else { return }
                await self.maybeGenerateLLMTitle(for: key)
            }
        }
        Task { await saveCurrentSession(in: window) }
    }

    // MARK: - Shared Send Logic

    @discardableResult
    func sendPrompt(
        _ prompt: String,
        displayText: String? = nil,
        attachments: [Attachment] = [],
        messageID: UUID = UUID(),
        skipAppendingUserMessage: Bool = false,
        readMessageIDs: [UUID]? = nil,
        initialMessages: [ChatMessage]? = nil,
        tempFilePaths: [String] = [],
        isStopHookReprompt: Bool = false,
        debugLogPrefix: String? = nil,
        includeIDEMCP: Bool = true,
        useProjectEffortForNewChat: Bool = false,
        implementationPlan: CodingPlan? = nil,
        streamId: UUID = UUID(),
        deliverToActiveTurn: Bool = false,
        newThreadSkipsHooks: Bool = false,
        in sourceWindow: WindowState
    ) async -> UUID? {
        let resumeKey = sourceWindow.currentSessionId ?? sourceWindow.newSessionKey
        usageLimitResumeTasks.removeValue(forKey: resumeKey)?.cancel()
        guard let project = sourceWindow.selectedProject else {
            handleError(AppError.noProjectSelected, in: sourceWindow)
            return nil
        }

        var window: WindowState
        if let id = sourceWindow.currentSessionId, initialMessages == nil,
           sessionStates[id]?.messages.isEmpty != false,
           let summary = allSessionSummaries.first(where: { $0.id == id }) ?? threadStore.fetch(id: id)?.toSummary() {
            await hydrateSessionIfNeeded(summary: summary, project: project)
            if sourceWindow.currentSessionId == id, sourceWindow.selectedProject?.id == project.id {
                window = sourceWindow
            } else {
                // Navigation during the read must not redirect this prompt to another thread.
                window = WindowState()
                window.currentSessionId = id
                window.selectedProject = project
            }
        } else {
            window = sourceWindow
        }

        if deliverToActiveTurn, let id = window.currentSessionId,
           let activeStream = sessionStates[id]?.activeStreamId, isStreaming(in: window) {
            let activeTask = sessionStates[id]?.streamTask
            if await steerActiveStream(text: displayText ?? prompt, attachments: attachments, preparedPrompt: prompt, in: window) {
                if !tempFilePaths.isEmpty {
                    Task {
                        await activeTask?.value
                        for path in tempFilePaths { try? FileManager.default.removeItem(atPath: path) }
                    }
                }
                return activeStream
            }
            // An agent without live input needs a fresh turn in this same chat.
            // Navigation during the provider handshake must not redirect it.
            let resolved = resolveCurrentSessionId(id)
            if window.currentSessionId != resolved || window.selectedProject?.id != project.id {
                window = WindowState()
                window.currentSessionId = resolved
                window.selectedProject = project
            }
        }
        if isStreaming(in: window) {
            // A new prompt interrupts the in-flight stream; the session isn't
            // stopping (a new turn begins now), so skip the session-stop hooks.
            await cancelStreaming(in: window, fireStopHooks: false)
        }

        if let debugLogPrefix {
            streamDebugLogPrefixes[streamId] = debugLogPrefix
        }
        let existingSessionId = window.currentSessionId
        let isNewSession = existingSessionId == nil
        if let agent = agentProfile(id: project.id) {
            // Resumed threads may still carry settings from the old chat pickers.
            applyAgentConversationSettings(agent, to: window)
        }
        let selection = effectiveModelSelection(in: window)
        let existingState = existingSessionId.flatMap { sessionStates[$0] }
        let basePermissionMode = conversationPermissionMode(
            existingState?.permissionMode ?? window.sessionPermissionMode ?? permissionMode, in: window
        )
        // Capture the model and effort together before preparing the turn.
        let effectiveProvider = existingState?.agentProvider ?? selection.provider
        let effectiveModel = existingState?.model ?? selection.model
        let sessionEffort = if let state = existingState {
            state.effort(fallingBackTo: window.sessionEffort)
        } else if useProjectEffortForNewChat {
            effectiveSessionEffort(in: window)
        } else {
            window.sessionEffort
        }
        let turnEffort = sessionEffort ?? (selectedEffort == "auto" ? nil : selectedEffort)
        let isPending = existingSessionId.map { window.pendingPlaceholderIds.contains($0) } ?? false
        // Resolve the resume id per provider: a thread that ran under Claude and
        // is now switched to Codex must NOT hand Codex the Claude session id.
        // The switched provider resumes its own recorded native id, or starts a
        // fresh native session when it has never run on this thread.
        let cliSessionId: String?
        if let existingSessionId, !isPending {
            cliSessionId = resumeSessionId(for: effectiveProvider, threadId: existingSessionId)
        } else {
            cliSessionId = nil
        }
        if let debugLogPrefix {
            logger.info("\(debugLogPrefix, privacy: .public) phase=sendPrompt stream=\(streamId) isNewSession=\(isNewSession, privacy: .public) isPending=\(isPending, privacy: .public) cliSession=\(cliSessionId ?? "<new>", privacy: .public)")
        }

        if isNewSession {
            let tempId = "pending-\(streamId.uuidString)"
            window.currentSessionId = tempId
            window.insertPendingPlaceholder(tempId)
            window.sessionAgentProvider = effectiveProvider
            window.sessionModel = effectiveModel
            window.sessionEffort = sessionEffort
            let snapPermission = window.sessionPermissionMode
            let pendingWorktreePath = window.pendingWorktreePath
            let pendingWorktreeBranch = window.pendingWorktreeBranch
            updateState(tempId) { state in
                state.agentProvider = effectiveProvider
                state.model = effectiveModel
                state.setEffort(sessionEffort)
                state.permissionMode = snapPermission
                state.worktreePath = pendingWorktreePath
                state.worktreeBranch = pendingWorktreeBranch
            }
            window.pendingWorktreePath = nil
            window.pendingWorktreeBranch = nil
        }

        let sessionKey = window.currentSessionId!
        if isStopHookReprompt { linkContinuation(streamId, of: sessionStates[sessionKey]?.lastTurnID) }

        // A real user turn clears the stop-hook auto-continue tally so a fresh
        // round of fix→fail→fix gets the full retry budget again. A reprompt
        // turn (this method calling itself) must not reset it. The code-review
        // fix-round counter resets on the same terms (and the review fix turn is
        // also sent with `isStopHookReprompt`, so it won't reset its own bound).
        if !isStopHookReprompt {
            sessionStates[sessionKey]?.todoContinuation = TodoContinuation()
            stopHookRepromptCounts[sessionKey] = nil
            reviewRoundBySession[sessionKey] = nil
            // Drop the carried-over review feedback too: a fresh user turn is a
            // new change, so the next review should start from scratch rather
            // than chasing the last turn's findings.
            lastReviewFeedbackBySession[sessionKey] = nil
            // A new follow-up message supersedes any pending/in-flight automatic
            // code review for this thread: cancel the countdown and stop the
            // review thread if it's already running. Auto-fix reprompts (sent
            // with `isStopHookReprompt`) deliberately don't cancel — they want
            // the re-review to run.
            reviewScheduler?.cancel(parentSessionKey: sessionKey, reason: .newMessage)
        }

        // Apply initialMessages if provided. Refuse to clobber an already-
        // populated in-memory list with an empty array — `editAndResend` is
        // the only documented caller and always supplies a non-empty truncated
        // history, so an empty `initial` would be a regression that erases
        // the user's chat.
        if let initial = initialMessages, !initial.isEmpty {
            updateState(sessionKey) { $0.messages = initial }
        } else if let initial = initialMessages, initial.isEmpty {
            let existing = sessionStates[sessionKey]?.messages.count ?? 0
            logger.error("[sendPrompt] refusing to overwrite \(existing) messages with empty initialMessages for session=\(sessionKey, privacy: .public)")
        }

        let wasFirstUserMessage = (sessionStates[sessionKey]?.messages.filter { $0.role == .user }.count ?? 0) == 0
        var history: [ChatMessage] = []
        if effectiveProvider == .flowcy {
            history = sessionStates[sessionKey]?.messages ?? []
            // Edit-and-resend seeds the transcript with the edited prompt already at the end.
            if skipAppendingUserMessage, initialMessages?.last?.role == .user {
                history.removeLast()
            }
        }
        if !skipAppendingUserMessage {
            updateState(sessionKey) { state in
                var message = ChatMessage(
                    id: messageID, role: .user,
                    content: displayText ?? prompt,
                    attachments: attachments
                )
                if isAgentProject(project.id) { message.agentHasRead = false }
                state.messages.append(message)
                state.inFlightUserAttachments = attachments
            }
            // A genuine user message resets the Send Message hook's once-per-session
            // guard so it can fire again. The hook's own injected message marks the
            // session *after* this point (in `sendCrossProject`), so it isn't cleared
            // here. Stop-hook reprompts aren't user turns and must not reset it.
            if !isStopHookReprompt {
                clearSetupSession(kind: HookSetupKind.sendMessage, sessionKey: sessionKey)
            }
        }

        // Insert the placeholder summary before kicking off title generation —
        // the Task below awaits and the lookup in maybeGenerateLLMTitle would
        // otherwise race the insertion at line ~1168 and bail with "no summary".
        if isNewSession {
            let initialTitle = ChatSession.placeholderTitle(from: implementationPlan?.goal ?? displayText ?? prompt)
            let placeholder = ChatSession(
                id: sessionKey,
                projectId: project.id,
                title: initialTitle,
                messages: [],
                agentProvider: effectiveProvider,
                model: effectiveModel,
                effort: sessionEffort,
                permissionMode: sessionStates[sessionKey]?.permissionMode,
                origin: effectiveProvider.defaultSessionOrigin,
                worktreePath: sessionStates[sessionKey]?.worktreePath,
                worktreeBranch: sessionStates[sessionKey]?.worktreeBranch,
                parentThreadId: implementationPlan?.id.uuidString,
                threadLabel: implementationPlan == nil ? nil : ChatSession.implementationLabel
            )
            if let implementationPlan {
                do {
                    try threadStore.saveCodingPlan(implementationPlan, implementation: placeholder.summary)
                    codingPlanRooms[implementationPlan.id]?.plan = implementationPlan
                } catch {
                    sessionStates.removeValue(forKey: sessionKey)
                    window.removePendingPlaceholder(sessionKey)
                    window.currentSessionId = nil
                    codingPlanRooms[implementationPlan.id]?.plan.lastError = error.localizedDescription
                    return nil
                }
            } else {
                threadStore.upsert(placeholder.summary)
            }
            allSessionSummaries.insert(placeholder.summary, at: 0)
            if newThreadSkipsHooks { threadsCreatedWithoutHooks.insert(sessionKey) }
            publishThreadCreated(placeholder.summary)
        } else if let index = allSessionSummaries.firstIndex(where: { $0.id == sessionKey }) {
            // Bring resumed task chats back into the visible sidebar immediately,
            // before streaming defers summary updates until completion.
            allSessionSummaries[index].updatedAt = lastResponseDate(from: stateForSession(sessionKey).messages)
            threadStore.upsert(allSessionSummaries[index])
        }

        // Kick off LLM title generation as soon as the first user message lands —
        // the rename runs concurrently with the stream so the sidebar title updates
        // without waiting for the assistant to reply.
        if wasFirstUserMessage,
           !skipAppendingUserMessage,
           !(sessionStates[sessionKey]?.titleGenerationTriggered ?? false)
        {
            updateState(sessionKey) { $0.titleGenerationTriggered = true }
            let titleKey = sessionKey
            Task { [weak self] in
                guard let self else { return }
                await self.maybeGenerateLLMTitle(for: titleKey)
            }
        }

        updateState(sessionKey) { state in
            state.isStreaming = true
            state.hasUncheckedCompletion = false
            state.activeStreamId = streamId
            state.lastTurnID = streamId
            state.streamingStartDate = Date()
            state.currentTurnOutputTokensByMessage.removeAll(keepingCapacity: true)
            state.currentTurnOutputTokensUnkeyed = 0
        }
        broadcastMobileSessionStatus(sessionID: sessionKey, kind: .streamingStarted)
        resumeTaskForStreamingSession(sessionKey)
        await beginTurnRecovery(sessionID: sessionKey, streamID: streamId)

        // Plan-mode boolean overrides the dropdown for the CLI `--permission-mode` flag only.
        // The dropdown choice is preserved and re-applied automatically once plan-mode is toggled back off.
        let cliPermissionMode: PermissionMode = window.sessionPlanMode ? .plan : basePermissionMode
        // PermissionServer registration uses the dropdown value directly so an explicit Auto
        // choice continues to auto-approve hook-matched tools while plan mode is on.
        // ExitPlanMode is always exempt from auto-approve (see PermissionServer.autoApproveReason),
        // so the plan card still surfaces.
        let hookSessionMode = basePermissionMode
        var hookSettingsPath: String?
        if effectiveProvider == .claudeCode, !cliPermissionMode.skipsHookPipeline {
            do {
                hookSettingsPath = try await permission.writeHookSettingsFile()
            } catch {
                logger.error("Failed to write hook settings: \(error.localizedDescription)")
            }
        }

        // Resume already has the sid; new sessions register on first system event.
        if let sid = cliSessionId {
            await permission.registerSession(sid: sid, projectKey: project.path,
                                             mode: sessionStates[sessionKey]?.permissionMode ?? hookSessionMode)
        }

        guard sessionStates[sessionKey]?.activeStreamId == streamId else { return nil }

        let effectiveCwd = sessionStates[sessionKey]?.worktreePath
            ?? allSessionSummaries.first(where: { $0.id == sessionKey })?.worktreePath
            ?? project.path
        if let debugLogPrefix {
            logger.info("\(debugLogPrefix, privacy: .public) phase=sendPromptReady stream=\(streamId) sessionKey=\(sessionKey, privacy: .public) provider=\(effectiveProvider.rawValue, privacy: .public) model=\(effectiveModel, privacy: .public) cwd=\(effectiveCwd, privacy: .public)")
        }

        let acpSelection = effectiveProvider == .acp ? acpSelectionParts(for: effectiveModel) : nil
        let userInitiated = !isStopHookReprompt && (!skipAppendingUserMessage || initialMessages != nil || readMessageIDs != nil)
        await CodingAnalyticsRecorder.shared.begin(
            threadID: sessionKey, projectID: project.id, turnID: streamId,
            prompt: userInitiated ? (displayText ?? prompt) : nil,
            provider: effectiveProvider,
            clientID: effectiveProvider == .acp
                ? (acpSelection?.clientId ?? sessionStates[sessionKey]?.acpClientId ?? selectedACPClientId) : nil,
            model: acpSelection?.model ?? effectiveModel,
            usageLimits: codingAnalyticsLimits(provider: effectiveProvider, model: effectiveModel,
                clientID: acpSelection?.clientId ?? sessionStates[sessionKey]?.acpClientId, phase: .start)
        )

        let receiptMessageIDs = readMessageIDs ?? (!skipAppendingUserMessage && isAgentProject(project.id) ? [messageID] : [])
        let includePriorContext = implementationPlan == nil
        guard sessionStates[sessionKey]?.activeStreamId == streamId else { return nil }
        let task = Task { [weak self, window] in
            guard let self else { return }
            await self.processStream(
                streamId: streamId,
                receiptMessageIDs: receiptMessageIDs,
                prompt: prompt,
                cwd: effectiveCwd,
                cliSessionId: cliSessionId,
                internalSessionKey: sessionKey,
                agentProvider: effectiveProvider,
                model: effectiveModel,
                effort: turnEffort,
                hookSettingsPath: hookSettingsPath,
                permissionMode: cliPermissionMode,
                hookSessionMode: hookSessionMode,
                projectId: project.id,
                includeIDEMCP: includeIDEMCP,
                includePriorContext: includePriorContext,
                history: history,
                window: window
            )
            for path in tempFilePaths {
                try? FileManager.default.removeItem(atPath: path)
            }
            self.agentTurnEnded(streamId, sessionKey: sessionKey)
        }
        sessionStates[sessionKey, default: SessionStreamState()].streamTask = task
        return streamId
    }

    // MARK: - Stream Processing

    func stateForSession(_ key: String) -> SessionStreamState {
        sessionStates[key] ?? SessionStreamState()
    }

    func updateState(_ key: String, _ mutate: (inout SessionStreamState) -> Void) {
        let prevMessages = sessionStates[key]?.messages ?? []
        let prevThinking = sessionStates[key]?.isThinking ?? false
        guard var state = sessionStates[key] else {
            var fresh = SessionStreamState()
            mutate(&fresh)
            sessionStates[key] = fresh
            broadcastMobileMessageDiff(sessionKey: key, prev: prevMessages, next: fresh.messages, isStreaming: fresh.isStreaming)
            broadcastMobileThinkingChange(sessionKey: key, prev: prevThinking, next: fresh.isThinking, isStreaming: fresh.isStreaming)
            return
        }
        mutate(&state)
        sessionStates[key] = state
        broadcastMobileMessageDiff(sessionKey: key, prev: prevMessages, next: state.messages, isStreaming: state.isStreaming)
        broadcastMobileThinkingChange(sessionKey: key, prev: prevThinking, next: state.isThinking, isStreaming: state.isStreaming)
    }

    /// Mirror `isThinking` transitions to paired mobile devices so the remote
    /// streaming indicator can show a "Thinking…" label. Only fires on an
    /// actual change — the flag flips repeatedly within a turn and we don't
    /// want to flood the relay with redundant updates.
    func broadcastMobileThinkingChange(sessionKey: String, prev: Bool, next: Bool, isStreaming: Bool) {
        guard prev != next, !MobileSyncService.shared.pairedDevices.isEmpty else { return }
        MobileSyncService.shared.broadcastSessionUpdate(
            sessionID: sessionKey,
            kind: .statusChanged,
            message: nil,
            isStreaming: isStreaming,
            isThinking: next
        )
    }

    func finalizeStreamSession(
        for sessionKey: String,
        trackUnreadCompletion: Bool = false,
        interrupted: Bool = false,
        extraMutations: ((inout SessionStreamState) -> Void)? = nil
    ) {
        flushPendingUpdates(for: sessionKey, forceText: true)
        settleTurn(sessionID: sessionKey, interrupted: interrupted)
        updateState(sessionKey) { state in
            state.flushTask?.cancel()
            state.flushTask = nil
            state.isStreaming = false
            state.isThinking = false
            state.needsNewMessage = false
            state.activeStreamId = nil
            state.streamTask = nil
            state.activeToolId = nil
            state.activeToolInputBuffer = ""
            state.textDeltaBuffer = ""
            state.pendingToolResults.removeAll()
            state.computerUseWindows.removeAll()
            state.lastStreamEventDate = nil
            state.liveBackgroundTaskIds.removeAll()
            state.pendingSteers.removeAll()

            if trackUnreadCompletion {
                let id = resolveCurrentSessionId(sessionKey)
                state.hasUncheckedCompletion = !viewedChatSessions.values.contains { resolveCurrentSessionId($0) == id }
            }
            extraMutations?(&state)

            let lastStreamingIdx = state.messages.indices.reversed().first {
                state.messages[$0].role == .assistant && state.messages[$0].isStreaming
            }
            for idx in state.messages.indices.reversed() where state.messages[idx].role == .assistant {
                let wasStreaming = idx == lastStreamingIdx || state.messages[idx].isStreaming
                let hasIncompleteTool = state.messages[idx].blocks.contains {
                    guard let tc = $0.toolCall else { return false }
                    return tc.result == nil && !tc.isKeepAlways
                }
                guard wasStreaming || hasIncompleteTool else { continue }
                state.messages[idx].isStreaming = false
                if idx == lastStreamingIdx {
                    state.messages[idx].isResponseComplete = !interrupted
                    if let start = state.streamingStartDate {
                        state.messages[idx].duration = Date().timeIntervalSince(start)
                    }
                }
                if interrupted {
                    state.messages[idx].markStreamInterrupted()
                } else {
                    state.messages[idx].finalizeToolCalls()
                }
                Self.stripNoOpText(at: idx, in: &state.messages)
            }
            state.streamingStartDate = nil
        }
        broadcastMobileSessionStatus(sessionID: sessionKey, kind: .streamingFinished)
        Task { @MainActor [weak self] in
            await self?.flushNextQueuedMessageIfNeeded(sessionID: sessionKey)
        }
    }
}

/// Resumes a single waiting `awaitSessionRename` caller. Same single-shot
/// pattern as `StreamCompletionWaiter` — guards against double-resume in the
/// race between the rename notification and the timeout task.
@MainActor
final class SessionRenameWaiter {
    private var continuation: CheckedContinuation<String?, Never>?

    init(continuation: CheckedContinuation<String?, Never>) {
        self.continuation = continuation
    }

    func resume(with value: String?) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: value)
    }
}

/// Resumes a single waiting `awaitStreamCompletion` caller. The class wrapper
/// guards against double-resume in the race between `recordStreamCompletion`
/// and the timeout task: whichever fires first wins, and the other becomes a
/// no-op when it finds the continuation already consumed.
@MainActor
final class StreamCompletionWaiter {
    private var continuation: CheckedContinuation<AppState.StreamCompletion?, Never>?
    let acceptsPartial: Bool

    init(
        continuation: CheckedContinuation<AppState.StreamCompletion?, Never>,
        acceptsPartial: Bool
    ) {
        self.continuation = continuation
        self.acceptsPartial = acceptsPartial
    }

    func resume(with value: AppState.StreamCompletion?) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: value)
    }
}
