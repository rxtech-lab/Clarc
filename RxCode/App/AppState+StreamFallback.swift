import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    func processStream(
        streamId: UUID,
        receiptMessageIDs: [UUID] = [],
        prompt: String,
        cwd: String,
        cliSessionId: String?,
        internalSessionKey: String,
        agentProvider: AgentProvider,
        model: String?,
        effort: String? = nil,
        hookSettingsPath: String?,
        permissionMode: PermissionMode = .default,
        hookSessionMode: PermissionMode? = nil,
        projectId: UUID,
        includeIDEMCP: Bool = true,
        includePriorContext: Bool = true,
        history: [ChatMessage] = [],
        referencedProjectIDs: [UUID] = [],
        assistantMessageID: UUID? = nil,
        window: WindowState
    ) async {
        let owner = agentOwning(projectId: projectId)
        let models: [AgentModel]
        if let owner, owner.agent.fallbackModels?.isEmpty == false {
            let role = agentToolRole(forSession: internalSessionKey, turnID: streamId)
            models = owner.agent.orderedFallbacks(after: agentProvider, model: model).filter {
                role != .mainAgent || $0.provider.supportsMainAgentRole
            }
        } else {
            models = []
        }
        // Keep one logical turn, job, user bubble and completion across provider attempts.
        // Follow-ups wait in the existing queue while a request can still be replayed.
        if !models.isEmpty { agentFallbackTurns.insert(streamId) }
        defer { agentFallbackTurns.remove(streamId) }
        var key = internalSessionKey
        var hooks = hookSettingsPath
        let originalClient = sessionStates[key]?.acpClientId
        for index in 0...models.count {
            let fallback = index == 0 ? nil : models[index - 1]
            let provider = fallback?.provider ?? agentProvider
            guard !Task.isCancelled, sessionStates[key]?.activeStreamId == streamId else { return }
            if let fallback {
                logger.info("[Agents] trying fallback \(index) provider=\(provider.rawValue, privacy: .public) model=\(fallback.id, privacy: .public)")
                updateState(key) {
                    $0.activeModelName = fallback.id
                    $0.acpClientId = originalClient
                }
                if provider == .claudeCode, !permissionMode.skipsHookPipeline, hooks == nil {
                    do { hooks = try await permission.writeHookSettingsFile() }
                    catch {
                        await interruptStream(sessionID: key, streamID: streamId, projectID: projectId, message: error.localizedDescription)
                        return
                    }
                }
            }
            // Never hand a different provider (or ACP client) the primary's native id.
            let nativeID = index == 0 ? cliSessionId : (
                provider == agentProvider && provider != .acp ? resumeSessionId(for: provider, threadId: key) : nil
            )
            let retry = await processStreamAttempt(
                streamId: streamId, receiptMessageIDs: receiptMessageIDs, prompt: prompt, cwd: cwd,
                cliSessionId: nativeID, internalSessionKey: key, agentProvider: provider,
                model: fallback?.id ?? model, effort: index == 0 ? effort : nil,
                hookSettingsPath: provider == .claudeCode ? hooks : nil, permissionMode: permissionMode,
                hookSessionMode: hookSessionMode, projectId: projectId, includeIDEMCP: includeIDEMCP,
                includePriorContext: includePriorContext, history: history, referencedProjectIDs: referencedProjectIDs,
                assistantMessageID: assistantMessageID, canRetry: index < models.count, isFallback: index > 0, window: window
            )
            key = resolveCurrentSessionId(key)
            if provider == .acp, index > 0, sessionStates[key]?.activeStreamId == nil {
                sessionStates[key]?.acpClientId = originalClient
            }
            if !retry { return }
        }
    }
}
