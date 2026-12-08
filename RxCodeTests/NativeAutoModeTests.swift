import XCTest
import RxCodeCore
@testable import RxCode

/// Auto hands permission review to each agent's own auto mode instead of RxCode
/// approving every call (which made Auto behave like Bypass).
final class NativeAutoModeTests: XCTestCase {

    // MARK: - Codex

    func testCodexAutoRoutesApprovalsToAutoReview() {
        XCTAssertEqual(CodexAppServer.codexApprovalsReviewer(permissionMode: .auto, planMode: false), "auto_review")
        XCTAssertEqual(CodexAppServer.codexApprovalPolicy(permissionMode: .auto, planMode: false), "on-request")
        XCTAssertEqual(CodexAppServer.codexSandboxMode(permissionMode: .auto, planMode: false), "workspace-write")
    }

    func testCodexOtherModesKeepUserReviewer() {
        for mode in [PermissionMode.default, .acceptEdits, .plan, .bypassPermissions] {
            XCTAssertEqual(CodexAppServer.codexApprovalsReviewer(permissionMode: mode, planMode: false), "user", "\(mode)")
        }
        XCTAssertEqual(CodexAppServer.codexApprovalsReviewer(permissionMode: .auto, planMode: true), "user")
        XCTAssertEqual(CodexAppServer.codexApprovalPolicy(permissionMode: .bypassPermissions, planMode: false), "never")
    }

    func testCodexThreadAndTurnParamsCarryReviewer() {
        let server = CodexAppServer()
        let start = server.threadStartParams(threadId: nil, cwd: "/tmp", permissionMode: .auto, planMode: false, ideInstructions: nil)
        XCTAssertEqual(start["approvalsReviewer"]?.stringValue, "auto_review")
        let turn = server.turnParams(threadId: "t", prompt: "hi", cwd: "/tmp", model: nil, permissionMode: .default, planMode: false)
        XCTAssertEqual(turn["approvalsReviewer"]?.stringValue, "user")
    }

    // MARK: - ACP

    func testACPModesWithAutoMode() throws {
        let result = try decode("""
        {"sessionId":"s","modes":{"currentModeId":"default","availableModes":[
          {"id":"default","name":"Default"},{"id":"auto","name":"Auto"},{"id":"bypassPermissions","name":"Bypass"}]}}
        """)
        let selector = try XCTUnwrap(ACPService.parseModeSelector(from: result))
        XCTAssertEqual(selector.transport, .sessionMode)
        XCTAssertEqual(selector.autoModeId, "auto")
        XCTAssertEqual(selector.baselineModeId, "default")
        XCTAssertEqual(ACPService.targetModeId(for: .auto, selector: selector), "auto")
        XCTAssertEqual(ACPService.targetModeId(for: .default, selector: selector), "default")
        XCTAssertEqual(ACPService.targetModeId(for: .auto, selector: selector, useThreadModel: true), "default")
        XCTAssertEqual(ACPService.targetModeId(for: .bypassPermissions, selector: selector), "bypassPermissions")
    }

    func testACPConfigOptionModeSelector() throws {
        let result = try decode("""
        {"sessionId":"s","configOptions":[
          {"id":"model","category":"model","type":"select","currentValue":"m","options":[{"value":"m","name":"M"}]},
          {"id":"mode","category":"mode","type":"select","currentValue":"read-only","options":[
            {"value":"read-only","name":"Read Only"},{"value":"auto","name":"Agent"},{"value":"full-access","name":"Full Access"}]}]}
        """)
        let selector = try XCTUnwrap(ACPService.parseModeSelector(from: result))
        XCTAssertEqual(selector.transport, .configOption(id: "mode"))
        XCTAssertEqual(selector.autoModeId, "auto")
        XCTAssertEqual(ACPService.targetModeId(for: .auto, selector: selector), "auto")
        XCTAssertEqual(ACPService.targetModeId(for: .acceptEdits, selector: selector), "read-only")
        XCTAssertEqual(ACPService.targetModeId(for: .bypassPermissions, selector: selector), "full-access")
    }

    func testACPWithoutAutoModeStaysInBaseline() throws {
        let result = try decode("""
        {"sessionId":"s","modes":{"currentModeId":"default","availableModes":[
          {"id":"default","name":"Default"},{"id":"yolo","name":"YOLO"}]}}
        """)
        let selector = try XCTUnwrap(ACPService.parseModeSelector(from: result))
        XCTAssertNil(selector.autoModeId)
        XCTAssertEqual(ACPService.targetModeId(for: .auto, selector: selector), "default")
    }

    // MARK: - PermissionServer

    func testAutoAsksUserWhenAgentReviewsAuto() async {
        let server = PermissionServer()
        await server.registerSession(sid: "s", projectKey: "p", mode: .auto)
        let (_, stream) = await server.subscribe()
        let decision = Task {
            await server.requestDecision(toolUseId: "edit", sessionId: "s", toolName: "Edit",
                                         toolInput: [:], mode: .auto, agentReviewsAuto: true)
        }
        var iterator = stream.makeAsyncIterator()
        let request = await iterator.next()
        XCTAssertEqual(request?.id, "edit")
        await server.respond(toolUseId: "edit", decision: .deny)
        let resolved = await decision.value
        XCTAssertEqual(resolved, .deny)
    }

    func testLegacyAutoStillApprovesWhenRxCodeOwnsAuto() async {
        let server = PermissionServer()
        await server.registerSession(sid: "s", projectKey: "p", mode: .auto)
        let decision = await server.requestDecision(toolUseId: "edit", sessionId: "s", toolName: "Edit",
                                                    toolInput: [:], mode: .auto)
        XCTAssertEqual(decision, .allow)
    }

    func testClaudeHookDefersOnlyInNativeAutoMode() async {
        let server = PermissionServer()
        await server.registerSession(sid: "s", projectKey: "p", mode: .auto)
        var defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertFalse(defers, "No init event yet")

        await server.recordClaudeCLIPermissionMode(sid: "s", mode: "default")
        defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertFalse(defers, "CLI fell back to Manual")

        await server.recordClaudeCLIPermissionMode(sid: "s", mode: "auto")
        defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertTrue(defers)
        for tool in ["ExitPlanMode", "AskUserQuestion", "mcp__cua_repl__js"] {
            let defersTool = await server.defersToClaudeAutoMode(sessionId: "s", toolName: tool)
            XCTAssertFalse(defersTool, tool)
        }

        await server.registerSession(sid: "s", projectKey: "p", mode: .default)
        defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertFalse(defers, "User switched to Ask mid-turn")
    }

    // MARK: - Default mode

    func testDefaultPermissionModeMigratesAskToAutoOnce() {
        let defaults = WorkspaceDefaults(workspaceID: "native-auto-test-\(UUID().uuidString)")
        defer {
            UserDefaults.standard.removeObject(forKey: defaults.key("selectedPermissionMode"))
            UserDefaults.standard.removeObject(forKey: defaults.key("permissionModeAutoDefaultMigrated"))
        }
        defaults.set(PermissionMode.default.rawValue, for: "selectedPermissionMode")
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .auto)

        // A later explicit Ask choice sticks.
        defaults.set(PermissionMode.default.rawValue, for: "selectedPermissionMode")
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .default)
    }

    func testDefaultPermissionModeKeepsOtherChoices() {
        let defaults = WorkspaceDefaults(workspaceID: "native-auto-test-\(UUID().uuidString)")
        defer {
            UserDefaults.standard.removeObject(forKey: defaults.key("selectedPermissionMode"))
            UserDefaults.standard.removeObject(forKey: defaults.key("permissionModeAutoDefaultMigrated"))
        }
        defaults.set(PermissionMode.bypassPermissions.rawValue, for: "selectedPermissionMode")
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .bypassPermissions)
    }

    func testFreshWorkspaceDefaultsToAuto() {
        let defaults = WorkspaceDefaults(workspaceID: "native-auto-test-\(UUID().uuidString)")
        defer { UserDefaults.standard.removeObject(forKey: defaults.key("permissionModeAutoDefaultMigrated")) }
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .auto)
    }

    private func decode(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }
}
