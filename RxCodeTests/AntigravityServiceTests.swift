import Foundation
import RxAgentClients
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class AntigravityServiceTests: XCTestCase {

    func testBuildArgumentsMapsModesModelEffortAndResume() {
        let args = AntigravityService.buildArguments(
            sessionId: "conv-123",
            model: "antigravity::gemini-4-neon",
            effort: "high",
            permissionMode: .auto
        )
        XCTAssertEqual(args, [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--mode", "auto",
            "--model", "gemini-4-neon",
            "--effort", "high",
            "--conversation", "conv-123",
        ])

        let bypassArgs = AntigravityService.buildArguments(
            sessionId: nil,
            model: "gemini-4-neon-xhigh",
            effort: "low",
            permissionMode: .bypassPermissions
        )
        XCTAssertEqual(bypassArgs, [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--dangerously-skip-permissions",
            "--model", "gemini-4-neon-xhigh",
        ])

        let planArgs = AntigravityService.buildArguments(
            sessionId: "conv-999",
            model: nil,
            effort: nil,
            permissionMode: .plan,
            isEphemeral: true
        )
        XCTAssertEqual(planArgs, [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--mode", "plan",
        ])
    }

    func testParseModelCatalogGroupsEffortVariantsAndPreservesOrchestrators() {
        let output = """
        \r⠋ Fetching available models...\r{"conversation_id":"","status":"SUCCESS","command":{"name":"models","data":{"models":[{"id":"gemini-4-neon-high","label":"Gemini 4 Neon (High)"},{"id":"gemini-4-neon-xhigh","label":"Gemini 4 Neon (XHigh)"},{"id":"gemini-4-neon-low","label":"Gemini 4 Neon (Low)"},{"id":"gemini-pro-orchestrator-neon","label":"Orchestrator (Neon)"},{"id":"claude-opus-5-5-medium","label":"Claude Opus 5.5 (Medium)"}]}}}
        """
        let catalog = AntigravityStreamParser.parseModelCatalog(from: output)
        XCTAssertEqual(catalog.models.map(\.id), [
            "gemini-4-neon",
            "gemini-pro-orchestrator-neon",
            "claude-opus-5-5",
        ])
        XCTAssertEqual(catalog.models.map(\.displayName), [
            "Gemini 4 Neon",
            "Orchestrator (Neon)",
            "Claude Opus 5.5",
        ])
        XCTAssertEqual(catalog.models.map(\.provider), [.antigravity, .antigravity, .antigravity])
        XCTAssertEqual(catalog.reasoningLevelsByModel["gemini-4-neon"]?.map(\.id), ["low", "high", "xhigh"])
        XCTAssertNil(catalog.reasoningLevelsByModel["gemini-pro-orchestrator-neon"])
        XCTAssertEqual(catalog.reasoningLevelsByModel["claude-opus-5-5"]?.map(\.id), ["medium"])
    }

    func testStreamParserTranslatesInitToolsDeltasReplaysAndResults() {
        var parser = AntigravityStreamParser()

        let initEvents = parser.parse(line: #"{"event":"init","conversation_id":"conv-1","init":{"model":"gemini-4-neon","tools":["read_file"]}}"#)
        guard case .system(let sys) = initEvents.first else {
            return XCTFail("Expected .system init event")
        }
        XCTAssertEqual(sys.sessionId, "conv-1")
        XCTAssertEqual(sys.model, "gemini-4-neon")

        let replayEvents = parser.parse(line: #"{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":0,"state":"DONE","step_type":"user_input"}}"#)
        guard case .user(let replay) = replayEvents.first else {
            return XCTFail("Expected .user replay event")
        }
        XCTAssertTrue(replay.isReplay)

        let toolStart = parser.parse(line: #"{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,"state":"ACTIVE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"/tmp/a.swift"}}}}"#)
        guard case .assistant(let toolMsg) = toolStart.first,
              case .toolUse(let toolId, let toolName, let input) = toolMsg.content.first else {
            return XCTFail("Expected tool use event")
        }
        XCTAssertEqual(toolId, "agy-step-1")
        XCTAssertEqual(toolName, "Read")
        XCTAssertEqual(input["file_path"]?.stringValue, "/tmp/a.swift")

        let toolDone = parser.parse(line: #"{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,"state":"DONE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","output":"ok"}}}"#)
        guard case .user(let toolResult) = toolDone.first else {
            return XCTFail("Expected tool result event")
        }
        XCTAssertEqual(toolResult.toolUseId, "agy-step-1")
        XCTAssertEqual(toolResult.content, "ok")
        XCTAssertFalse(toolResult.isError)

        let delta = parser.parse(line: #"{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":2,"state":"ACTIVE","step_type":"agent_response","text_delta":"Hello"}}"#)
        guard case .textDelta(let text) = delta.first else {
            return XCTFail("Expected text delta")
        }
        XCTAssertEqual(text, "Hello")

        let result = parser.parse(line: #"{"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS","response":"Hello","duration_seconds":1.5,"num_turns":1,"usage":{"input_tokens":100,"output_tokens":20,"cache_read_tokens":50}}}"#)
        guard case .result(let res) = result.first else {
            return XCTFail("Expected result event")
        }
        XCTAssertEqual(res.sessionId, "conv-1")
        XCTAssertFalse(res.isError)
        XCTAssertEqual(res.durationMs, 1500)
        XCTAssertEqual(res.usage?.inputTokens, 100)
        XCTAssertEqual(res.usage?.cacheReadInputTokens, 50)
    }

    func testAppStateCanSteerAndSteerQueuedMessageViaDirectAntigravityCLI() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeAgy = dir.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/env python3
        import json, sys, time

        sid = "agy-session-42"
        print(json.dumps({"event": "init", "conversation_id": sid, "init": {"model": "gemini-4-neon", "tools": []}}), flush=True)
        step = 0
        turn = 0
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            content = msg["message"]["content"]
            turn += 1
            print(json.dumps({"event": "step_update", "step_update": {"conversation_id": sid, "step_index": step, "state": "DONE", "step_type": "user_input"}}), flush=True)
            step += 1
            if turn == 1:
                print(json.dumps({"event": "step_update", "step_update": {"conversation_id": sid, "step_index": step, "state": "ACTIVE", "step_type": "agent_response", "text_delta": "first reply"}}), flush=True)
                time.sleep(0.4)
                print(json.dumps({"event": "step_update", "step_update": {"conversation_id": sid, "step_index": step, "state": "DONE", "step_type": "agent_response"}}), flush=True)
                step += 1
                print(json.dumps({"event": "result", "result": {"conversation_id": sid, "status": "SUCCESS", "response": "first reply", "num_turns": 1}}), flush=True)
            else:
                reply = f"steered:{content}"
                print(json.dumps({"event": "step_update", "step_update": {"conversation_id": sid, "step_index": step, "state": "ACTIVE", "step_type": "agent_response", "text_delta": reply}}), flush=True)
                print(json.dumps({"event": "step_update", "step_update": {"conversation_id": sid, "step_index": step, "state": "DONE", "step_type": "agent_response"}}), flush=True)
                step += 1
                print(json.dumps({"event": "result", "result": {"conversation_id": sid, "status": "SUCCESS", "response": reply, "num_turns": turn}}), flush=True)
        """#
        try script.write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let service = AntigravityService(binaryPathOverride: fakeAgy.path)
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        appState.agentBackendOverrides[.antigravity] = service
        appState.antigravityInstallation = AntigravityInstallation(
            kind: .officialCLI,
            executablePath: fakeAgy.path,
            arguments: [],
            version: "1.5.29",
            source: .localBin
        )
        appState.antigravityAccountStatus = AntigravityAccountStatus(state: .googleOAuth, accountEmail: "user@example.com")
        let project = Project(name: "AntigravityCLI", path: dir.path, gitHubRepo: nil)
        appState.projects = [project]

        let window = WindowState()
        window.selectedProject = project
        window.sessionAgentProvider = .antigravity
        window.sessionModel = "gemini-4-neon"

        XCTAssertTrue(appState.canSteer(in: window))

        let streamId = try XCTUnwrap(await appState.sendPrompt("hello", includeIDEMCP: false, in: window))
        for _ in 0..<100 {
            if appState.stateForSession("agy-session-42").textDeltaBuffer.contains("first reply")
                || appState.stateForSession("agy-session-42").messages.contains(where: { $0.content.contains("first reply") }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(appState.canSteer(in: window))
        appState.enqueueMessage(text: "redirect now", attachments: [], in: window)
        let queued = try XCTUnwrap(window.messageQueue.first)
        let steered = await appState.steerQueuedMessage(id: queued.id, in: window)
        XCTAssertTrue(steered)

        _ = await appState.awaitStreamCompletion(streamId: streamId, timeout: 10, acceptsPartial: false)

        let messages = appState.stateForSession("agy-session-42").messages
        XCTAssertEqual(messages.filter { $0.role == .user }.map(\.content), ["hello", "redirect now"])
        XCTAssertTrue(messages.contains(where: { $0.role == .assistant && $0.content.contains("first reply") }))
        XCTAssertTrue(messages.contains(where: { $0.role == .assistant && $0.content.contains("steered:redirect now") }))
        XCTAssertTrue(window.messageQueue.isEmpty)
    }
}
