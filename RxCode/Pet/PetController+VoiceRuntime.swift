import AppKit
import Foundation
import os
import RxAgentClients
import RxAgentCore
import RxAgentVoice
import RxCodeCore

// MARK: - Voice Engine Construction, State Sync & Background Monitor

extension PetController {
    func makeLocalCallAudio(for mode: PetVoiceModeKind) -> PetVoiceAudioDriver {
        PetVoiceAudioDriver(suppressesCaptureDuringPlayback: mode == .localPipeline,
                            inputDeviceUID: configuration.microphoneDeviceUID,
                            outputDeviceUID: configuration.speakerDeviceUID)
    }

    func buildVoiceSession(for mode: PetVoiceModeKind, audio: any VoiceAudioDriver,
                           appState: AppState, targetProject: Project?, scope: String,
                           generation: UUID? = nil, recognizer: (any SpeechRecognizing)? = nil) async throws -> VoiceSession {
        let hwAudio = audio as? PetVoiceAudioDriver
        let persona = agentProfile(in: appState)
        let baseInstructions = Self.buildVoiceSystemInstructions(appState: appState, targetProject: targetProject,
                                                                 configuration: configuration, persona: persona)
        let memoryContext = await petMemoryContext(in: appState)
        var instructions = baseInstructions + "\n\n" + memoryContext
        try checkVoiceStartGeneration(generation)
        let history = try await prepareVoiceHistory(in: appState, scope: scope, generation: generation)
        instructions += "\n\n" + history.context

        switch mode {
        case .codexRealtime:
            let realtimeContext = Self.buildRealtimeVoiceContext(
                configuration: configuration, memory: memoryContext, history: history, persona: persona
            )
            let notifications = PetRealtimeVoiceNotifications()
            realtimeNotifications = notifications
            let transport = hwAudio == nil ? .websocket : configuration.codexTransport
            let useWebRTC = transport == .webRTC
            let realtimeDevice = useWebRTC ? PetRTCDevice() : nil
            hwAudio?.realtimeDevice = realtimeDevice
            var sessionRef: VoiceSession?
            let historyBinding = voiceHistoryBinding
            var engine = PetCodexRealtimeEngine(
                prepareLaunch: { [weak self, weak appState] in
                    guard let self, let appState else { throw VoiceError.invalidState }
                    var launch = try await self.prepareCodexRealtimeLaunch(appState: appState, project: targetProject, transport: transport, historyBinding: historyBinding)
                    launch.realtimeContext = realtimeContext
                    return launch
                },
                releaseIDEMCP: { [weak appState] sessionKey in
                    await appState?.ideMCPServer.release(sessionKey: sessionKey)
                },
                onLevels: { [weak self] input, output in
                    Task { @MainActor [weak self] in
                        guard let self, let session = sessionRef, self.voiceSession === session else { return }
                        session.meters.input = session.isMuted ? 0 : input
                        session.meters.output = session.isMuted ? 0 : output
                        if useWebRTC {
                            if session.lifecycle == .active {
                                self.speechPlayback.updateRemoteLevel(session.meters.output)
                            } else { self.speechPlayback.reset() }
                        }
                    }
                },
                onConnected: { [weak self, weak hwAudio] in
                    if hwAudio != nil { await self?.playVoiceConnectedSound() }
                },
                onToolEvent: { [weak self] event in
                    await self?.handlePetToolEvent(event)
                },
                bindWebRTCMuteHandler: { [weak self] muteSetter in
                    Task { @MainActor [weak self] in
                        self?.realtimeToolCueMute = muteSetter
                        hwAudio?.captureDidChange = { enabled in
                            muteSetter(!enabled)
                        }
                    }
                },
                notifications: notifications
            )

            if let realtimeDevice {
                engine.makePeer = { CodexRealtimePeer(device: realtimeDevice, onStateChange: $0) }
            }

            switch await engine.readiness() {
            case .ready:
                break
            case .needsSetup(let msg), .needsDownload(let msg):
                throw VoiceError.unavailable(msg)
            }

            try checkVoiceStartGeneration(generation)
            let session = VoiceSession(
                engine: engine,
                audio: audio,
                config: VoiceSessionConfig(instructions: instructions)
            )
            hwAudio?.meters = session.meters
            hwAudio?.speechPlayback = speechPlayback
            sessionRef = session
            currentHardwareAudioDriver = hwAudio
            return session

        case .localPipeline:
            let cwd = targetProject?.path ?? FileManager.default.homeDirectoryForCurrentUser.path
            var selectedAgent = generalAgent(in: appState) ?? appState.defaultTaskAgent()
            selectedAgent.provider = selectedAgent.provider ?? appState.selectedAgentProvider
            let boundAgent = selectedAgent
            let responder = PetCustomAgentResponder(
                buildTurnSetup: { [weak self, weak appState] text, _, resumeID in
                    guard let self, let appState else { throw VoiceError.invalidState }
                    await self.pairedVoiceAudio?.beginAssistantTurn()
                    return try await self.prepareCustomAgentTurn(
                        userText: text, resumeSessionID: resumeID, contextOverride: baseInstructions,
                        workingDirectoryOverride: URL(fileURLWithPath: cwd), agentOverride: boundAgent,
                        boundAppState: appState
                    )
                },
                onToolEvent: { [weak self] event in await self?.handlePetToolEvent(event) }
            )
            let engine = PetStreamingPipelineVoiceEngine(
                recognizer: recognizer ?? localRecognizer,
                synthesizer: localSynthesizer,
                responder: responder,
                readinessCheck: { [weak self, weak appState] in
                    guard let self, let appState else { return .needsSetup("Pet controller unavailable.") }
                    return await self.checkPipelineReadiness(in: appState, agent: boundAgent)
                }
            )

            switch await engine.readiness() {
            case .ready:
                break
            case .needsSetup(let msg), .needsDownload(let msg):
                throw VoiceError.unavailable(msg)
            }

            try checkVoiceStartGeneration(generation)
            let session = VoiceSession(
                engine: engine,
                audio: audio,
                config: VoiceSessionConfig(instructions: instructions)
            )
            hwAudio?.meters = session.meters
            hwAudio?.speechPlayback = speechPlayback
            currentHardwareAudioDriver = hwAudio
            return session
        }
    }

    func prepareCodexRealtimeLaunch(
        appState: AppState,
        project: Project?,
        transport: CodexRealtimeTransportPreference,
        historyBinding: PetVoiceHistoryBinding? = nil,
        threadID: String? = nil,
        toolRole: AgentToolRole = .direct
    ) async throws -> PetCodexRealtimeEngine.LaunchParameters {
        let sessionKey = "pet-codex-realtime-\(UUID().uuidString.lowercased())"
        historyBinding?.runtimeSessionKey = sessionKey
        appState.bindManagedMCP(sessionKey: threadID ?? sessionKey, projectID: project?.id, provider: .codex,
                                profileID: threadID.flatMap { appState.agentContext(forSession: $0)?.agent.id }
                                    ?? agentProfile(in: appState)?.id)
        let cwdPath = project?.path ?? FileManager.default.homeDirectoryForCurrentUser.path
        let callTools = toolRole == .mainAgent ? project.map { AgentVoiceTools(app: appState, agentID: $0.id) } : nil
        let idePort = await appState.ideMCPServer.allocate(
            sessionKey: sessionKey,
            capabilities: RxCodeCore.AgentProvider.codex.staticCapabilities, handler: callTools, toolSessionKey: threadID
        )
        let bridge = idePort.map { IDEMCPServer.bridgeCommand(forPort: $0) }
        var rawPairs = await appState.mcp.codexConfigOverrides(
            projectPath: cwdPath,
            bridgeCommand: bridge,
            disableAllServers: false,
            role: toolRole
        ) + CodexAppServer.toolRoleOverrides(toolRole)
        guard bridge != nil, let binary = await appState.codex.findCodexBinary() else {
            await appState.ideMCPServer.release(sessionKey: sessionKey)
            throw VoiceError.unavailable("Could not start the RxCode MCP bridge for Codex voice.")
        }
        do {
            rawPairs += try await appState.codex.mcpLaunchOverrides(binary: binary, cwd: cwdPath, overrides: rawPairs)
            // Wait for agent tools before the first spoken request.
            if callTools != nil { rawPairs += ["-c", "mcp_servers.rxcode-ide.required=true"] }
        } catch {
            await appState.ideMCPServer.release(sessionKey: sessionKey)
            throw error
        }
        let bareOverrides = CodexConfigOverrideParser.extractBareOverrides(from: rawPairs)
        return PetCodexRealtimeEngine.LaunchParameters(
            workingDirectory: URL(fileURLWithPath: cwdPath),
            transportPreference: transport,
            voice: configuration.resolvedCodexVoice.rawValue,
            model: configuration.codexRealtimeModel.isEmpty ? nil : configuration.codexRealtimeModel,
            configOverrides: bareOverrides,
            binaryPath: binary,
            isReadOnly: toolRole == .mainAgent,
            sessionKey: sessionKey,
            idePort: idePort,
            requestApproval: { [weak self, weak appState] params in
                guard let self, let appState else { return false }
                // Commands, edits and wider access belong to helpers.
                if toolRole == .mainAgent { return false }
                var details = ["reason", "command", "message"].compactMap { params[$0]?.stringValue }
                if let permissions = params["permissions"],
                   let data = try? JSONEncoder().encode(permissions),
                   let text = String(data: data, encoding: .utf8) {
                    details.append("Requested access: \(text)")
                }
                let fallback = String(data: (try? JSONEncoder().encode(params)) ?? Data(), encoding: .utf8)
                let request = ConfirmationTool.Request(
                    title: threadID == nil ? "Allow Companion Action?" : "Allow Agent Action?",
                    message: details.isEmpty ? fallback : details.joined(separator: "\n\n"),
                    confirmLabel: "Allow", cancelLabel: "Deny"
                )
                let petEnabled = await self.configuration.isEnabled
                if threadID == nil && !petEnabled { await self.openCompanionWindow() }
                return await appState.requestAgentConfirmation(request, sessionKey: threadID ?? sessionKey)
            },
            onUserTurn: { [weak self] in
                if threadID == nil { await self?.hidePreviousToolCalls() }
            }
        )
    }

    func prepareCustomAgentTurn(
        userText: String,
        priorConversation: String = "",
        resumeSessionID: String?,
        sessionKeyOverride: String? = nil,
        contextOverride: String? = nil,
        workingDirectoryOverride: URL? = nil,
        agentOverride: TaskAgentConfig? = nil,
        attachments: [AgentAttachment] = [],
        history: [AgentMessage] = [],
        boundAppState: AppState? = nil
    ) async throws -> PetCustomAgentResponder.ResolvedTurnSetup {
        guard let appState = boundAppState ?? appState else {
            throw VoiceError.unavailable("No active RxCode workspace is available.")
        }

        let effectiveAgent = agentOverride ?? generalAgent(in: appState) ?? appState.defaultTaskAgent()
        let provider = effectiveAgent.provider ?? appState.selectedAgentProvider
        var requestedModel = effectiveAgent.model
        let targetProject = resolveTargetProject(in: appState)
        let cwdPath = workingDirectoryOverride?.path ?? targetProject?.path ?? FileManager.default.homeDirectoryForCurrentUser.path

        let sessionKey: String
        if let sessionKeyOverride {
            sessionKey = sessionKeyOverride
        } else if let existing = activePipelineSessionKey {
            sessionKey = existing
        } else {
            let fresh = "pet-voice-\(UUID().uuidString.lowercased())"
            activePipelineSessionKey = fresh
            sessionKey = fresh
        }

        var client: any RxAgentCore.AgentClient
        let acpID = appState.acpSelectionParts(for: requestedModel)?.clientId ?? appState.selectedACPClientId
        appState.bindManagedMCP(sessionKey: sessionKey, projectID: targetProject?.id, provider: provider,
                                acpClientID: acpID, profileID: agentProfile(in: appState)?.id)
        switch provider {
        case .claudeCode:
            client = ClaudeCodeClient()
        case .codex:
            client = CodexClient()
        case .acp:
            let split = appState.acpSelectionParts(for: requestedModel)
            let clientID = split?.clientId ?? appState.selectedACPClientId
            requestedModel = split?.model ?? requestedModel
            let chosenSpec = appState.acpClients.first { $0.id == clientID && $0.enabled }
                ?? appState.acpClients.first { $0.enabled }
            guard let spec = chosenSpec, let acpClient = SDKBackendFactory.makeACPClient(spec) else {
                throw VoiceError.unavailable("No enabled ACP client is configured. Add or enable one in Settings → Agent.")
            }
            client = acpClient
        case .flowcy:
            throw VoiceError.unavailable("Choose a tool-capable agent in Pet Settings.")
        case .localAgent:
            if requestedModel == nil || requestedModel?.isEmpty == true {
                requestedModel = appState.localModels.installed.first { !$0.studioKind.isStudio }?.id
            }
            let ideTools = IDEToolHarnessBridge.makeAllTools(
                capabilities: provider.staticCapabilities,
                additionalTools: appState.voiceCallTools(forSession: sessionKey)
                    + (await appState.managedMCPTools(sessionKey: sessionKey)),
                sessionKeyProvider: { sessionKey },
                callHandler: { [weak appState] name, args, key in
                    guard let appState else { throw VoiceError.invalidState }
                    return try await appState.ideHandleToolCall(name: name, arguments: args, sessionKey: key)
                }
            )
            client = LocalAgentBackendFactory.makeHarnessClient(
                store: appState.localModels,
                additionalTools: ideTools,
                taskModel: { [weak appState] kind in
                    appState?.studioSetupTaskModel(for: kind)
                }
            )
        }

        let idePort = await appState.ideMCPServer.allocate(
            sessionKey: sessionKey,
            capabilities: provider.staticCapabilities
        )
        let bridge = idePort.map { IDEMCPServer.bridgeCommand(forPort: $0) }
        if provider == .codex {
            guard let bridge, let binary = await appState.codex.findCodexBinary() else {
                throw VoiceError.unavailable("Could not start the RxCode MCP bridge for Codex voice.")
            }
            let overrides = await appState.mcp.codexConfigOverrides(projectPath: cwdPath, bridgeCommand: bridge)
            let isolation = try await appState.codex.mcpLaunchOverrides(binary: binary, cwd: cwdPath, overrides: overrides)
            client = CodexClient(binaryPath: binary, configOverrides: CodexConfigOverrideParser.extractBareOverrides(from: isolation))
        }
        var sdkMCPs: [RxAgentCore.MCPServerSpec] = []
        if let bridge {
            sdkMCPs.append(.stdio(name: "rxcode-ide", command: bridge.command, args: bridge.args))
        }

        var context = contextOverride ?? Self.buildVoiceSystemInstructions(
            appState: appState, targetProject: targetProject, configuration: configuration, persona: agentProfile(in: appState)
        )
        var priorContext = priorConversation
        if sessionKey.hasPrefix("pet-voice-"), let binding = voiceHistoryBinding {
            binding.runtimeSessionKey = sessionKey
            let archive = try await voiceHistoryStore.archive(scope: binding.scope)
            if archive.id == binding.conversationID { priorContext = archive.context }
        }
        if !priorContext.isEmpty { context += "\n\n" + priorContext }
        let memory = await petMemoryContext(in: appState, query: userText)
        if !memory.isEmpty { context += "\n\n" + memory }
        if sessionKey.hasPrefix("pet-chat-") {
            context += "\nThis is a typed conversation. Use Markdown when it helps explain your response."
        }
        let request = AgentSendRequest(
            turnID: UUID(),
            threadID: SDKAgentBackend.threadID(forSessionKey: sessionKey),
            resumeSessionID: resumeSessionID,
            prompt: userText,
            attachments: attachments,
            workingDirectory: URL(fileURLWithPath: cwdPath),
            model: requestedModel,
            effort: effectiveAgent.effort,
            permissionMode: .bypassPermissions,
            planMode: false,
            contextText: context,
            mcpServers: sdkMCPs,
            permissions: SDKPermissionResolver(server: appState.permission, sessionKey: sessionKey,
                                               hasIDEBridge: bridge != nil, provider: provider),
            history: history
        )

        return PetCustomAgentResponder.ResolvedTurnSetup(
            client: client,
            sendRequest: request,
            sessionKey: sessionKey
        )
    }

    func checkPipelineReadiness(in boundApp: AppState? = nil, agent: TaskAgentConfig? = nil) async -> VoiceEngineReadiness {
        guard let appState = boundApp ?? appState else {
            return .needsSetup("Open an RxCode workspace first.")
        }
        let effective = agent ?? generalAgent(in: appState) ?? appState.defaultTaskAgent()
        let provider = effective.provider ?? appState.selectedAgentProvider
        switch provider {
        case .claudeCode:
            return await ClaudeCodeClient().isAvailable()
                ? .ready
                : .needsSetup("Claude Code CLI is not installed. Install it or choose another custom agent in Pet Settings.")
        case .codex:
            return await CodexClient().isAvailable()
                ? .ready
                : .needsSetup("Codex CLI is not installed. Install it or choose another custom agent in Pet Settings.")
        case .acp:
            let hasEnabled = appState.acpClients.contains(where: \.enabled)
            return hasEnabled
                ? .ready
                : .needsSetup("No ACP client is enabled. Enable one in Settings → Agent or pick another custom agent.")
        case .flowcy:
            return .needsSetup("Choose a tool-capable agent in Pet Settings.")
        case .localAgent:
            let hasChatModel = appState.localModels.installed.contains { !$0.studioKind.isStudio }
            return hasChatModel
                ? .ready
                : .needsDownload("No local chat model is installed. Download an MLX or GGUF model in Local Models first.")
        }
    }

    func resolveTargetProject(in appState: AppState) -> Project? {
        if let pinned = configuration.pinnedProjectId,
           let matched = appState.projects.first(where: { $0.id == pinned }) {
            return matched
        }
        return appState.projects.first
    }

    func playVoiceConnectedSound() {
        guard !phoneOwnsAudio else { return }
        voiceConnectingSounds.update(isRunning: false, didFinish: false)
        // Realtime startup can return before the transport is ready. Keep its card
        // visible until the engine delivers the actual connected event.
        if actionStatusOverlayMessage == "Connecting \(PetVoiceModeKind.codexRealtime.shortTitle)…" {
            actionStatusOverlayMessage = nil
        }
        guard configuration.isEnabled, !isMuted, let session = voiceSession, !AppSupport.isTestProcess else { return }
        if let driver = currentHardwareAudioDriver, driver.playConnectedCue() {
            logger.info("Played voice connected cue through voice audio engine")
            return
        }
        // The connected event can arrive before the hardware graph starts.
        let generation = muteGeneration
        Task { @MainActor [weak self, weak session] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, let session, self.voiceSession === session, !self.phoneOwnsAudio, self.configuration.isEnabled,
                  self.muteGeneration == generation else { return }
            self.voiceConnectedSound?.stop()
            let sound = NSSound(named: "Hero")?.copy() as? NSSound
            sound?.playbackDeviceIdentifier = self.configuration.speakerDeviceUID
            sound?.volume = 0.6
            self.voiceConnectedSound = sound
            let started = sound?.play() ?? false
            self.logger.info("Played voice connected system sound (started: \(started))")
        }
    }

    func startVoiceStateSyncLoop(for session: VoiceSession) {
        stateSyncTask?.cancel()
        stateSyncTask = Task { @MainActor [weak self, weak session] in
            var lastTranscriptText = ""
            while !Task.isCancelled, let self, let session, self.voiceSession === session {
                await self.persistVoiceHistory(for: session)
                if self.currentHardwareAudioDriver != nil {
                    session.meters.output = self.speechPlayback.envelope.level()
                }
                self.refreshPetState()

                if let lastAssistant = session.transcript.last(where: { !$0.isUser }),
                   !lastAssistant.text.isEmpty,
                   lastAssistant.text != lastTranscriptText {
                    lastTranscriptText = lastAssistant.text
                    self.showBubble(
                        PetBubbleMessage(
                            title: self.character.displayName,
                            text: lastAssistant.text,
                            isProactive: false,
                            action: nil
                        ),
                        duration: lastAssistant.isFinal ? 12.0 : 30.0
                    )
                }

                if case .failed(let err) = session.lifecycle {
                    self.voiceCallFailure = err.localizedDescription
                    if !self.phoneOwnsAudio { self.voiceConnectingSounds.update(isRunning: false, didFinish: false) }
                    self.actionStatusOverlayMessage = nil
                    self.alertErrorMessage = err.localizedDescription
                    break
                }
                if session.lifecycle == .stopped {
                    if !self.phoneOwnsAudio { self.voiceConnectingSounds.update(isRunning: false, didFinish: false) }
                    self.actionStatusOverlayMessage = nil
                    break
                }

                try? await Task.sleep(for: .milliseconds(100))
            }
            if let self, let session, self.voiceSession === session {
                await self.persistVoiceHistory(for: session)
            }
            self?.refreshPetState()
        }
    }

    func refreshPetState() {
        refreshToolSounds()
        if petState.isWalking {
            panelController.updatePanelLayout()
            return
        }

        if let session = voiceSession {
            switch session.lifecycle {
            case .connecting:
                petState.status = .thinking
                petState.mood = .focused
                petState.activeToolName = activeToolDescription
                panelController.updatePanelLayout()
                return
            case .active:
                petState.activeToolName = activeToolDescription
                if isStandaloneSpeaking {
                    petState.status = .speaking
                    petState.mood = .happy
                } else if activeToolDescription != nil || session.activity == .usingTools {
                    petState.status = .working
                    petState.mood = .focused
                } else {
                    switch session.activity {
                    case .listening:
                        petState.status = livePartialUserText.isEmpty ? .listening : .userSpeaking
                        petState.mood = .curious
                    case .userSpeaking:
                        petState.status = .userSpeaking
                        petState.mood = .curious
                    case .thinking:
                        petState.status = .thinking
                        petState.mood = .focused
                    case .usingTools:
                        petState.status = .working
                        petState.mood = .focused
                    case .agentSpeaking:
                        petState.status = isMuted ? .thinking : .speaking
                        petState.mood = isMuted ? .focused : .happy
                    }
                }
                panelController.updatePanelLayout()
                return
            case .paused:
                petState.status = .idle
                petState.mood = .neutral
                panelController.updatePanelLayout()
                return
            case .failed:
                petState.status = .failed
                petState.mood = .concerned
                panelController.updatePanelLayout()
                return
            case .idle, .stopping, .stopped:
                break
            }
        }

        petState.activeToolName = nil
        if isStandaloneSpeaking {
            petState.status = .speaking
            petState.mood = .happy
        } else if petState.status == .celebrating || petState.status == .failed {
            // Preserve transient celebratory / error status until its timer resets it
        } else if !toolActivity.pending.isEmpty || isSendingText || (appState?.inProgressSessionCount ?? 0) > 0 {
            petState.status = .working
            petState.mood = .focused
        } else if Date().timeIntervalSince(lastInteractionAt) > 300 {
            petState.status = .sleeping
            petState.mood = .sleepy
        } else {
            petState.status = .idle
            if petState.mood == .sleepy || petState.mood == .focused {
                petState.mood = .neutral
            }
        }
        panelController.updatePanelLayout()
    }

    func startBackgroundMonitorIfNeeded() {
        guard schedulerTask == nil else { return }
        schedulerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let self, self.configuration.isEnabled {
                    if let appState = self.appState {
                        self.observeIncomingPetPrompts(in: appState)
                    }
                    await self.checkScheduledDailyReportIfNeeded()
                    self.refreshPetState()
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func observeIncomingPetPrompts(in appState: AppState) {
        let petConfirmations = appState.agentPrompts.confirmations.filter {
            $0.sessionKey.hasPrefix("pet-") && !$0.isMinimized
        }
        let confirmIDs = Set(petConfirmations.map(\.id))
        let newConfirms = confirmIDs.subtracting(lastObservedConfirmationIDs)
        lastObservedConfirmationIDs = confirmIDs

        // Interactive views belong to the floating pet, so they must not reopen
        // the companion window after the user closes it.
        if !configuration.isEnabled && !newConfirms.isEmpty {
            openCompanionWindow()
        }
    }

    private func checkScheduledDailyReportIfNeeded() async {
        guard configuration.dailyReportAutoEnabled, !isGeneratingDailyReport else { return }
        let now = Date()
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        guard let y = comps.year, let m = comps.month, let d = comps.day,
              let hour = comps.hour, let minute = comps.minute else {
            return
        }
        let todayKey = String(format: "%04d-%02d-%02d", y, m, d)
        guard configuration.lastAutoDailyReportDayKey != todayKey else { return }

        let nowMinutes = hour * 60 + minute
        let scheduledMinutes = configuration.dailyReportHour * 60 + configuration.dailyReportMinute
        if nowMinutes >= scheduledMinutes && nowMinutes <= scheduledMinutes + 30 {
            configuration.lastAutoDailyReportDayKey = todayKey
            await triggerDailyReport(speakAloud: isVoiceActive || configuration.proactiveMode == .voiceAndBubble, openSheet: false)
        }
    }
}
