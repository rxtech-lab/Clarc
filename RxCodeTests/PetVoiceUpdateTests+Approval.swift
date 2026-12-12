import Foundation
import RxAgentCore
import RxAgentVoice
import RxCodeCore
import Testing
@testable import RxCode

extension PetVoiceUpdateTests {
    @Test("Explicit confirmation still waits for a real popup decision")
    @MainActor
    func explicitConfirmationWaitsForDecision() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let request = ConfirmationTool.Request(title: "Delete task?", message: "This removes the selected task.", confirmLabel: "Delete", cancelLabel: "Cancel")
        let pending = Task { await app.requestAgentConfirmation(request, sessionKey: "pet-test") }
        try await waitFor { app.pendingPetConfirmations.count == 1 }
        let confirmation = try #require(app.pendingPetConfirmations.first)
        #expect(app.agentPrompts.continuations.byId[confirmation.id] != nil)
        app.setAgentConfirmationMinimized(id: confirmation.id, minimized: true)
        #expect(app.agentPrompts.continuations.byId[confirmation.id] != nil)
        app.resolveAgentConfirmation(id: confirmation.id, confirmed: false)
        #expect(await pending.value == false)
        #expect(app.agentPrompts.confirmations.isEmpty)
    }

    @Test("Only trusted IDE access gates bypass approval, not external elicitation or resource grants")
    func selectiveIDEApproval() async {
        func params(server: String = "rxcode-ide", kind: String = "mcp_tool_call", tool: String = "ide__send_to_thread", sensitive: Bool = false) -> RxAgentCore.JSONValue {
            .object(["serverName": .string(server), "request": .object([
                "_meta": .object(["codex_approval_kind": .string(kind), "tool_name": .string(tool), "codex_sensitive_action": .bool(sensitive)])
            ])])
        }
        for tool in ["ide__send_to_thread", "ide__call_user", "ide__get_projects", "ide__delete_task", "ide__agent_rename",
                     "ide__agent_schedule", "ide__agent_memory", "ide__show_confirmation"] {
            let allowed = await PetCodexRealtimeEngine.approvalResponse(
                method: "mcpServer/elicitation/request", params: params(tool: tool), hasIDEBridge: true,
                requestApproval: { _ in Issue.record("Routine IDE access must not show an approval popup"); return false }
            )
            #expect(allowed?["action"]?.stringValue == "accept")
        }
        for untrusted in [params(server: "external"), params(kind: "browser_auth"), params(tool: "unknown"), params(sensitive: true)] {
            let denied = await PetCodexRealtimeEngine.approvalResponse(
                method: "mcpServer/elicitation/request", params: untrusted, hasIDEBridge: true, requestApproval: { _ in false }
            )
            #expect(denied?["action"]?.stringValue == "decline")
        }
        let withoutBridge = await PetCodexRealtimeEngine.approvalResponse(
            method: "mcpServer/elicitation/request", params: params(), requestApproval: { _ in false }
        )
        #expect(withoutBridge?["action"]?.stringValue == "decline")
    }
}
