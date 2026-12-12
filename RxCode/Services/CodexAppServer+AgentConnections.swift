import Foundation
import os
import RxCodeCore

extension CodexAppServer {
    /// Only personal Agent turns are eligible. Each checkout is exclusive and
    /// must match the complete launch configuration, including the IDE port.
    struct AgentConfiguration: Equatable {
        let binary: String
        let cwd: String
        let model: String?
        let permissionMode: PermissionMode
        let overrides: [String]
        let accountGeneration: Int
    }

    struct AgentConnection {
        let configuration: AgentConfiguration
        let handles: RunningProcess
        // Keep the same pipe reader across turns, including partial JSON lines.
        let lines: AsyncStream<String>
        let expiry: Task<Void, Never>
        let idleSince = ContinuousClock.now
    }

    func keepAgentConnection(
        streamId: UUID, threadId: String, configuration: AgentConfiguration, lines: AsyncStream<String>
    ) {
        guard !Task.isCancelled, configuration.accountGeneration == accountGeneration,
              let handles = running[streamId], handles.process.isRunning,
              pendingSteerReplies[streamId]?.isEmpty != false else { return }
        running.removeValue(forKey: streamId)
        discardAgentConnection(threadId)
        if idleAgents.count >= 4, let oldest = idleAgents.min(by: { $0.value.idleSince < $1.value.idleSince })?.key {
            discardAgentConnection(oldest)
        }
        let expiry = Task { [weak self] in
            // Keep the coordinator warm while its helpers work between messages.
            do { try await Task.sleep(for: .seconds(900)) } catch { return }
            await self?.expireAgentConnection(threadId)
        }
        idleAgents[threadId] = AgentConnection(configuration: configuration, handles: handles, lines: lines, expiry: expiry)
    }

    private func expireAgentConnection(_ threadId: String) {
        guard !Task.isCancelled else { return }
        discardAgentConnection(threadId)
    }

    func discardAgentConnection(_ threadId: String) {
        guard let idle = idleAgents.removeValue(forKey: threadId) else { return }
        idle.expiry.cancel()
        idle.handles.close()
    }

    func invalidateAgentConnections() {
        accountGeneration += 1
        for key in Array(idleAgents.keys) { discardAgentConnection(key) }
    }

    /// Recheck the tool inventory before writing any user input. This round
    /// trip also drains trailing notifications from the preceding turn. A
    /// failed check can safely fall back to a fresh process before turn/start.
    func checkoutAgentConnection(
        streamId: UUID, threadId: String, configuration: AgentConfiguration, hasIDEBridge: Bool, allowsComputerUse: Bool
    ) async throws -> AgentConnection? {
        guard let idle = idleAgents.removeValue(forKey: threadId) else { return nil }
        idle.expiry.cancel()
        guard idle.configuration == configuration, idle.handles.process.isRunning else {
            idle.handles.close()
            return nil
        }
        running[streamId] = idle.handles
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            await self?.expireAgentProbe(streamId)
        }
        defer { timeout.cancel() }
        do {
            var inventory = BridgedMCPInventory(requiresBridge: hasIDEBridge, allowsComputerUse: allowsComputerUse)
            var params: [String: JSONValue] = ["threadId": .string(threadId), "detail": .string("toolsAndAuthOnly")]
            try Self.writeJSONLine(Self.request(id: 5, method: "mcpServerStatus/list", params: params), to: idle.handles.stdin)
            for await line in idle.lines {
                try Task.checkCancellation()
                guard let object = Self.decodeObject(line), let id = Self.idString(object["id"]) else { continue }
                guard id == "5", object["method"] == nil, let result = object["result"] else { break }
                switch try inventory.advance(after: result, cwd: configuration.cwd) {
                case .ready:
                    if running[streamId] != nil, configuration.accountGeneration == accountGeneration { return idle }
                case .nextPage(let cursor):
                    params["cursor"] = .string(cursor)
                    try Self.writeJSONLine(Self.request(id: 5, method: "mcpServerStatus/list", params: params), to: idle.handles.stdin)
                    continue
                case .retry:
                    break
                }
                break
            }
        } catch {
            logger.info("Discarding unavailable Codex Agent connection")
        }
        // Explicit cancellation removes the stream. Never relaunch it as a
        // cold turn just because its pipe closed during the inventory check.
        guard running[streamId] != nil else { throw CancellationError() }
        finalize(streamId: streamId)
        try Task.checkCancellation()
        return nil
    }

    private func expireAgentProbe(_ streamId: UUID) {
        guard !Task.isCancelled else { return }
        running[streamId]?.close()
    }
}
