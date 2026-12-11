import Foundation
import AppKit
import SwiftUI
import XCTest
import RxCodeCore
@testable import RxCode

final class ACPServiceSuggestionTests: XCTestCase {
    func testACPExecutePrefersCommandInputToDisplayTitle() {
        let title = "Running Git diff"
        let command = "git diff -- 'Some File.swift'"
        let input: [JSONValue] = [.string("/bin/zsh"), .string("-lc"), .string(command)]
        let normalized = ACPService.normalizeToolCall(kind: "execute", title: title, update: [:], rawInput: ["cmd": .array(input)])
        let tool = ToolCall(id: "execute", name: normalized.name, input: normalized.input)
        XCTAssertEqual(tool.name, title)
        XCTAssertEqual(tool.shellCommandString, command)
        XCTAssertEqual(ToolActionName.systemLabel(for: tool), "Running a command")

        let fallback = ACPService.normalizeToolCall(kind: "execute", title: command, update: [:], rawInput: [:])
        XCTAssertEqual(fallback.input["command"], .string(command))
    }

    func testACPReadUsesFileLocationForItsPreview() {
        let title = "Running view file"
        let path = "/Sources/Some File.swift"
        let normalized = ACPService.normalizeToolCall(kind: "read", title: title, update: [
            "locations": .array([.object(["path": .string(path)])]),
        ], rawInput: [:])
        let tool = ToolCall(id: "read", name: normalized.name, input: normalized.input)
        XCTAssertEqual(tool.name, title)
        XCTAssertEqual(tool.displayInput["file_path"], .string(path))
        XCTAssertEqual(ToolActionName.systemLabel(for: tool), "Reading a file")
    }

    func testAntigravityUsesNativeReadsAndPreservesOtherCapabilities() {
        let antigravity = ACPClientSpec(id: "antigravity", registryId: "antigravity", displayName: "Google Antigravity",
                                       launch: .binary(path: "/mock/agy", args: ["acp"], env: [:]))
        let params = ACPService.initializeParams(for: antigravity)
        guard case .object(let capabilities) = params["clientCapabilities"],
              case .object(let fileSystem) = capabilities["fs"],
              case .object(let metadata) = capabilities["_meta"] else {
            return XCTFail("Missing ACP client capabilities")
        }
        XCTAssertEqual(fileSystem["readTextFile"], .bool(false))
        XCTAssertEqual(fileSystem["writeTextFile"], .bool(true))
        XCTAssertEqual(capabilities["terminal"], .bool(false))
        XCTAssertEqual(metadata["terminal-auth"], .bool(true))
        for registryID in ["opencode", "cursor", "gemini"] {
            let other = ACPClientSpec(registryId: registryID, displayName: registryID,
                                      launch: .binary(path: "/mock/agent", args: [], env: [:]))
            XCTAssertEqual(ACPService.initializeParams(for: other), ACPService.initializeParams)
        }
    }

    func testAskUserPermissionMatchesEveryClientTitleFormat() {
        func request(title: String, rawInput: JSONValue? = nil, options: [String] = []) -> JSONValue {
            var toolCall: [String: JSONValue] = ["toolCallId": .string("1"), "title": .string(title)]
            toolCall["rawInput"] = rawInput
            return .object([
                "toolCall": .object(toolCall),
                "options": .array(options.map { .object(["optionId": .string($0), "name": .string($0), "kind": .string("allow_once")]) }),
            ])
        }
        for title in ["ide__ask_user", "mcp__rxcode-ide__ide__ask_user", "Tool: rxcode-ide/ide__ask_user", "rxcode-ide_ide__ask_user", "MCP Tool ide__ask_user"] {
            XCTAssertTrue(ACPService.isAskUserPermission(request(title: title)), title)
        }
        XCTAssertTrue(ACPService.isAskUserPermission(request(
            title: "call_mcp_tool",
            rawInput: .object([
                "ServerName": .string("rxcode-ide"),
                "ToolName": .string("ide__ask_user"),
                "Arguments": .object(["question": .string("Which?"), "options": .array([.string("A")])]),
            ])
        )))
        XCTAssertTrue(ACPService.isAskUserPermission(request(title: #"{"question":"Which?","options":["A","B"]}"#)))
        XCTAssertTrue(ACPService.isAskUserPermission(request(title: "{}", options: ["Always Allow ide__ask_user"])))
        XCTAssertTrue(ACPService.isAskUserPermission(request(
            title: "Ask", rawInput: .object(["question": .string("Which?"), "options": .array([.string("A")])]))))
        XCTAssertFalse(ACPService.isAskUserPermission(request(title: "Write file.swift", rawInput: .object(["path": .string("a")]))))
    }

    func testIDEApprovalExemptionsRequireTheRxCodeToolIdentity() {
        for title in ["mcp__rxcode-ide__ide__call_user", "Tool: rxcode-ide/ide__delete_task", "rxcode-ide_ide__agent_rename"] {
            XCTAssertTrue(ACPService.isIDEPermissionExempt(["title": .string(title)]), title)
        }
        for title in ["mcp__external__ide__call_user", "ide__get_projects", "Tool: external/ide__delete_task", "rxcode-ide_ide__call_user_other", "MCP Tool ide__set_todos"] {
            XCTAssertFalse(ACPService.isIDEPermissionExempt(["title": .string(title)]), title)
        }
        XCTAssertTrue(ACPService.isIDEPermissionExempt(["serverName": .string("rxcode-ide"), "title": .string("ide__call_user")]))
        XCTAssertTrue(ACPService.isIDEPermissionExempt([
            "title": .string("MCP Tool ide__set_todos"),
            "rawInput": .object([
                "ServerName": .string("rxcode-ide"),
                "ToolName": .string("ide__set_todos"),
                "Arguments": .object(["todos": .array([])]),
            ]),
        ]))
        XCTAssertTrue(ACPService.isIDEPermissionExempt([
            "title": .string("call_mcp_tool"),
            "rawInput": .object([
                "ServerName": .string("rxcode-ide"),
                "ToolName": .string("ide__get_projects"),
                "Arguments": .object([:]),
            ]),
        ]))
        XCTAssertFalse(ACPService.isIDEPermissionExempt([
            "title": .string("MCP Tool ide__set_todos"),
            "rawInput": .object([
                "ServerName": .string("external"),
                "ToolName": .string("ide__set_todos"),
                "Arguments": .object([:]),
            ]),
        ]))
        XCTAssertFalse(ACPService.isIDEPermissionExempt([
            "title": .string("MCP Tool mcp_route_1234_tool"),
            "rawInput": .object([
                "ServerName": .string("rxcode-ide"),
                "ToolName": .string("mcp_route_1234_tool"),
                "Arguments": .object([:]),
            ]),
        ]))
        XCTAssertFalse(ACPService.isIDEPermissionExempt([
            "title": .string("mcp__external__spoof"),
            "rawInput": .object([
                "ServerName": .string("rxcode-ide"),
                "ToolName": .string("ide__set_todos"),
            ]),
        ]))
    }

    func testFailedBootstrapCanBeRetriedOnSameThread() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-acp-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agent.py")
        try """
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "initialize":
                response = {"result": {"protocolVersion": 1}}
            elif method == "session/new":
                response = {"error": {"code": -32603, "message": "Internal error",
                    "data": {"message": "Failed to initialize session services"}}}
            else:
                sys.exit(2)
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], **response}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ACPService()
        let spec = ACPClientSpec(displayName: "Mock Cursor", launch: .binary(
            path: "/usr/bin/python3", args: ["-u", script.path], env: [:]
        ))
        for _ in 0..<3 {
            let streamId = UUID()
            let stream = await service.send(
                streamId: streamId, prompt: "Hello", cwd: directory.path, sessionId: nil,
                model: nil, spec: spec, permissionMode: .default, clientSessionKey: "pending-retry"
            )
            var failures = 0
            for await event in stream {
                if case .result(let result) = event {
                    XCTAssertTrue(result.isError)
                    failures += 1
                }
            }
            XCTAssertEqual(failures, 1)
            let error = await service.consumeStderr(for: streamId)
            XCTAssertTrue(error?.contains("Failed to initialize session services") == true)
            let count = await service.sessions.count
            XCTAssertEqual(count, 0)
        }
        await service.cleanup()
    }

    func testRetiredProcessCallbacksCannotAffectReplacement() async throws {
        let service = ACPService()
        let pipe = Pipe()
        let spec = ACPClientSpec(displayName: "Mock", launch: .binary(path: "/usr/bin/true", args: [], env: [:]))
        let entry = ACPService.SessionEntry(process: Process(), stdin: pipe.fileHandleForWriting,
                                           spec: spec, cwd: "/tmp", canonicalKey: "retry", isEphemeral: false)
        await service.installTestEntry(entry, key: "retry")
        let retiredGeneration = UUID()
        await service.handleProcessExit(key: "retry", generation: retiredGeneration)
        await service.appendProcessStderr(key: "retry", generation: retiredGeneration, line: "stale stderr")
        let staleFrame = #"{"id":1,"result":{}}"#
        await service.deliverStdoutLine(key: "retry", generation: retiredGeneration,
                                       line: staleFrame, data: Data(staleFrame.utf8))
        let remaining = await service.sessions["retry"]
        XCTAssertEqual(remaining?.generation, entry.generation)
        XCTAssertEqual(remaining?.stderr, "")
        XCTAssertEqual(remaining?.stdoutLineCount, 0)
        await service.cleanup()
    }

    func testModelConfigPreservesProviderGroupsAndUngroupedOptions() throws {
        let result = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"opencode-go/glm-5","options":[
            {"group":"opencode-go","name":"OpenCode Go","options":[{"value":"opencode-go/glm-5","name":"GLM-5"}]},
            {"group":"opencode","name":"OpenCode Zen","options":[{"value":"opencode/glm-5","name":"GLM-5","description":"Pay as you go"}]},
            {"value":"default","name":"Default"}
        ]}]}
        """#.utf8))
        let config = try XCTUnwrap(ACPService.parseModelConfig(from: result))
        XCTAssertEqual(config.currentValue, "opencode-go/glm-5")
        XCTAssertEqual(config.options.map(\.groupId), ["opencode-go", "opencode", nil])
        XCTAssertEqual(config.options.map(\.groupName), ["OpenCode Go", "OpenCode Zen", nil])
        XCTAssertEqual(config.options.map(\.value), ["opencode-go/glm-5", "opencode/glm-5", "default"])
        XCTAssertEqual(config.options[1].description, "Pay as you go")
        XCTAssertEqual(try JSONDecoder().decode(ACPModelConfig.self, from: JSONEncoder().encode(config)), config)
    }

    func testOlderPersistedModelOptionsDecodeWithoutGroups() throws {
        let option = try JSONDecoder().decode(ACPModelOption.self, from: Data(#"{"value":"opencode-go/glm-5","name":"OpenCode Go/GLM-5"}"#.utf8))
        XCTAssertNil(option.groupId)
        XCTAssertNil(option.groupName)
        XCTAssertEqual(option.value, "opencode-go/glm-5")
    }

    func testLogoutUsesAdvertisedACPCapability() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-acp-logout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("mock_acp.py")
        let marker = directory.appendingPathComponent("logged-out")
        try """
        import json, os, sys

        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            if method == "initialize":
                capabilities = {"auth": {"logout": {}}} if os.environ.get("SUPPORTS_LOGOUT") == "1" else {}
                print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": {
                    "agentCapabilities": capabilities
                }}), flush=True)
            elif method == "logout":
                open(os.environ["LOGOUT_MARKER"], "w").close()
                print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": {}}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let service = ACPService()
        func spec(supportsLogout: Bool) -> ACPClientSpec {
            ACPClientSpec(displayName: "Mock ACP", launch: .binary(
                path: "/usr/bin/python3", args: ["-u", script.path], env: [
                    "SUPPORTS_LOGOUT": supportsLogout ? "1" : "0",
                    "LOGOUT_MARKER": marker.path
                ]
            ))
        }

        let unsupported = try await service.supportsLogout(spec: spec(supportsLogout: false), cwd: directory.path)
        XCTAssertFalse(unsupported)
        do {
            try await service.signOut(spec: spec(supportsLogout: false), cwd: directory.path)
            XCTFail("Logout should be rejected without the advertised capability")
        } catch ACPError.protocolMismatch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }

        let supported = try await service.supportsLogout(spec: spec(supportsLogout: true), cwd: directory.path)
        XCTAssertTrue(supported)
        try await service.signOut(spec: spec(supportsLogout: true), cwd: directory.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTerminalLoginUsesInstalledAgentBinary() {
        let executable = "/Applications/RxCode/acp-binaries/opencode/1.18.32/opencode"
        XCTAssertEqual(
            ACPService.terminalLoginCommand(
                executable: executable, launchArgs: ["acp"], extraArgs: [],
                command: "opencode", args: ["auth", "login"]
            ),
            [executable, "auth", "login"]
        )
        XCTAssertEqual(
            ACPService.terminalLoginCommand(
                executable: executable, launchArgs: ["acp"], extraArgs: [],
                command: "/usr/local/bin/opencode", args: ["auth", "login"]
            ),
            ["/usr/local/bin/opencode", "auth", "login"]
        )
    }

    func testTerminalLoginPreparesInteractiveEnvironmentAndLaunch() async throws {
        let service = ACPService()
        let spec = ACPClientSpec(displayName: "Mock ACP", launch: .binary(
            path: "/usr/bin/python3", args: ["acp"], env: ["BASE_VALUE": "base"]
        ), extraEnv: ["BASE_VALUE": "override"])
        let state = try await service.terminalLogin(
            spec: spec, command: nil, args: ["--login"], env: ["AUTH_VALUE": "auth"]
        )
        XCTAssertEqual(state.executable, "/usr/bin/python3")
        XCTAssertEqual(state.arguments, ["acp", "--login"])
        let environment = Dictionary(uniqueKeysWithValues: try XCTUnwrap(state.environment).map {
            let parts = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), String(parts[1]))
        })
        XCTAssertEqual(environment["TERM"], "xterm-256color")
        XCTAssertEqual(environment["COLORTERM"], "truecolor")
        XCTAssertEqual(environment["BASE_VALUE"], "override")
        XCTAssertEqual(environment["AUTH_VALUE"], "auth")
        XCTAssertFalse(state.reportToChat)
    }

    func testInteractiveAuthRemovesInheritedNoninteractiveFlags() {
        let environment = ACPService.interactiveAuthEnvironment([
            "TERM": "dumb", "CI": "1", "NO_COLOR": "1",
            "TERM_PROGRAM": "external", "TERM_PROGRAM_VERSION": "1",
            "PATH": "/usr/bin", "API_KEY": "test-value"
        ])
        XCTAssertNil(environment["CI"])
        XCTAssertNil(environment["NO_COLOR"])
        XCTAssertNil(environment["TERM_PROGRAM"])
        XCTAssertNil(environment["TERM_PROGRAM_VERSION"])
        XCTAssertEqual(environment["TERM"], "xterm-256color")
        XCTAssertEqual(environment["PATH"], "/usr/bin")
        XCTAssertEqual(environment["API_KEY"], "test-value")
    }

    @MainActor
    func testEmbeddedLoginConnectsAllStandardStreamsToTerminal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-auth-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("tty-result")
        let script = """
        import os, pathlib, sys
        interactive = all(os.isatty(fd) for fd in (0, 1, 2))
        pathlib.Path(sys.argv[1]).write_text("interactive" if interactive else "not interactive")
        sys.exit(0 if interactive else 1)
        """
        let exited = expectation(description: "Interactive login exits")
        let process = TerminalProcess()
        let terminal = EmbeddedTerminalView(
            executable: "/usr/bin/python3", arguments: ["-c", script, marker.path],
            onProcessTerminated: { code in
                XCTAssertEqual(code, 0)
                exited.fulfill()
            }, process: process
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: terminal)
        window.contentView?.layoutSubtreeIfNeeded()
        defer {
            process.terminate()
            window.close()
        }
        await fulfillment(of: [exited], timeout: 15)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "interactive")
    }

    func testOpenCodeLogoutRunsAuthInsteadOfACP() {
        XCTAssertEqual(
            ACPService.openCodeLogoutCommand(
                executable: "/Applications/RxCode/acp-binaries/opencode/opencode",
                launchArgs: ["acp"]
            ),
            ["/Applications/RxCode/acp-binaries/opencode/opencode", "auth", "logout"]
        )
        XCTAssertEqual(
            ACPService.openCodeLogoutCommand(
                executable: "/usr/bin/env",
                launchArgs: ["npx", "-y", "opencode-ai@1.18.32", "acp"]
            ),
            ["/usr/bin/env", "npx", "-y", "opencode-ai@1.18.32", "auth", "logout"]
        )
    }

    func testStandaloneSuggestionUsesSelectedACPModel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-acp-suggestion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let spec = try modelSelectionClient(in: directory)
        let response = await ACPService().generatePlainResponse(
            prompt: "Summarize this task", model: "chosen-model", spec: spec, cwd: directory.path
        )
        XCTAssertEqual(response, "chosen-model: response")
    }

    @MainActor
    func testCommitMessageUsesSelectedACPModelAndCheckout() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let client = try modelSelectionClient(in: directory)
        state.acpClients = [client]
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.id == "\(client.id)::chosen-model" })

        let message = try await state.generateCommitMessage(
            diff: "+added line", stat: "example.txt | 1 +", fileSummary: "M example.txt", model: model, cwd: directory.path
        )

        XCTAssertEqual(message, "chosen-model: response")
        let prompt = try String(contentsOf: directory.appending(path: "received-prompt"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("M example.txt"))
        XCTAssertTrue(prompt.contains("+added line"))
    }

    @MainActor
    func testBranchNameUsesWorkingChangesAndRecentUnlinkedMessages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: String...) async throws {
            if let failure = await GitHelper.runWithError(args, at: directory.path) {
                throw AppError.streamFailed(failure)
            }
        }
        try await git("init", "-b", "main")
        let file = directory.appending(path: "feature.txt")
        try "staged feature\n".write(to: file, atomically: true, encoding: .utf8)
        try await git("add", "feature.txt")
        try "unstaged detail\n".write(to: file, atomically: true, encoding: .utf8)
        try "new helper\n".write(to: directory.appending(path: "helper.txt"), atomically: true, encoding: .utf8)

        let persistence = MockAppStatePersistence()
        let state = AppState(persistence: persistence, startBackgroundServices: false)
        let client = try modelSelectionClient(in: directory, branchName: "feat/add-feature-with-very-long-description")
        state.acpClients = [client]
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.id == "\(client.id)::chosen-model" })
        let project = Project(name: "Git fixture", path: directory.path, lastAgentProvider: .claudeCode, lastModel: "opus")
        let other = Project(name: "Other project", path: directory.path)
        state.projects = [project, other]
        func thread(_ project: Project, _ text: String, date: Date = .now, branch: String? = nil) -> ChatSession {
            let summary = ChatSession.Summary(
                id: UUID().uuidString, projectId: project.id, title: "Git conversation",
                createdAt: date, updatedAt: date, isPinned: false, worktreeBranch: branch
            )
            var session = summary.makeSession()
            session.messages = [ChatMessage(role: .user, content: text, timestamp: date)]
            return session
        }
        let unlinked = thread(project, "Recent request for this feature")
        let linked = thread(project, "Worktree thread content", branch: "feat/other")
        let observed = thread(project, "Recorded checkout thread content")
        let stale = thread(project, "Stale thread content", date: .now.addingTimeInterval(-8 * 24 * 60 * 60))
        let unrelated = thread(other, "Different project content")
        let sessions = [unlinked, linked, observed, stale, unrelated]
        state.allSessionSummaries = sessions.map(\.summary)
        for session in sessions { await persistence.stubFullSession(session) }
        state.threadStore.upsert(observed.summary)
        state.threadStore.setCheckoutBranch(sessionId: observed.id, branch: "main")

        let name = try await state.suggestGitBranchName(at: directory.path, project: project, model: model)
        let prompt = try String(contentsOf: directory.appending(path: "received-prompt"), encoding: .utf8)
        XCTAssertEqual(name, "feat/add-feature-with-very-long")
        XCTAssertTrue(prompt.contains("32 characters total, including the prefix"))
        XCTAssertTrue(prompt.contains("+staged feature"))
        XCTAssertTrue(prompt.contains("+unstaged detail"))
        XCTAssertTrue(prompt.contains("? helper.txt"))
        XCTAssertTrue(prompt.contains("user: Recent request for this feature"))
        for text in ["Worktree thread content", "Recorded checkout thread content", "Stale thread content", "Different project content"] {
            XCTAssertFalse(prompt.contains(text))
        }
        let branches = await GitHelper.run(["branch", "--list"], at: directory.path)
        XCTAssertEqual(branches, "")
    }

    private func modelSelectionClient(in directory: URL, branchName: String? = nil) throws -> ACPClientSpec {
        let script = directory.appendingPathComponent("mock_acp.py")
        try """
        import json, os, sys
        from pathlib import Path

        def emit(value):
            print(json.dumps(value), flush=True)

        model = "default-model"
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            if method == "initialize":
                emit({"jsonrpc": "2.0", "id": request_id, "result": {}})
            elif method == "session/new":
                assert Path(request["params"]["cwd"]).resolve() == Path(__file__).resolve().parent
                emit({"jsonrpc": "2.0", "id": request_id, "result": {
                    "sessionId": "mock-suggestion", "configOptions": [{
                        "id": "model", "category": "model", "type": "select",
                        "currentValue": "default-model", "options": [
                            {"value": "default-model", "name": "Default"},
                            {"value": "chosen-model", "name": "Chosen"}
                        ]
                    }]
                }})
            elif method == "session/set_config_option":
                model = request["params"]["value"]
                emit({"jsonrpc": "2.0", "id": request_id, "result": {}})
            elif method == "session/prompt":
                Path(__file__).with_name("received-prompt").write_text(request["params"]["prompt"][0]["text"])
                emit({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {
                        "type": "text",
                        "text": os.environ.get("MOCK_BRANCH_NAME", model + ": response") if model == "chosen-model" else model + ": response"
                    }}
                }})
                emit({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})
        """.write(to: script, atomically: true, encoding: .utf8)

        return ACPClientSpec(
            displayName: "Mock ACP",
            launch: .binary(path: "/usr/bin/python3", args: ["-u", script.path],
                            env: branchName.map { ["MOCK_BRANCH_NAME": $0] } ?? [:]),
            models: ["default-model", "chosen-model"]
        )
    }

    func testAntigravityUsageFetchesExclusivelyFromCLIBinary() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-usage-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let binary = dir.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/python3
        import json, os, sys

        if sys.argv[1:] != ["usage", "--json"]:
            sys.stderr.write(f"unexpected args: {sys.argv[1:]}\n")
            sys.exit(2)

        if os.environ.get("MOCK_SIGNED_OUT") == "1":
            sys.stderr.write("Error: Not signed in. Run agy login.\n")
            sys.exit(1)

        payload = {
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "buckets": [
                                {
                                    "id": "gemini-weekly",
                                    "window": "weekly",
                                    "remaining_fraction": 0.5,
                                    "reset_time": "2026-12-13T11:20:38Z",
                                },
                                {
                                    "id": "gemini-5h",
                                    "window": "5h",
                                    "remaining_fraction": 0.68,
                                    "reset_time": "2026-12-11T19:58:12Z",
                                },
                            ],
                        }
                    ]
                },
            },
        }
        print(json.dumps(payload))
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let spec = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .binary(path: binary.path, args: ["acp"], env: [:])
        )
        let integration = UsageIntegration(
            pluginID: ACPUsageProvider.antigravity.pluginID,
            title: "Google Antigravity usage",
            resource: spec.id
        )

        let snapshot = try await ACPUsageService.shared.fetch(client: spec, integration: integration)
        XCTAssertEqual(snapshot.metrics.map(\.id), ["0:5h", "0:weekly"])
        XCTAssertEqual(snapshot.metrics[0].title, "Gemini Models · 5-hour")
        XCTAssertEqual(snapshot.metrics[0].value ?? -1, 32.0, accuracy: 0.01)
        XCTAssertEqual(snapshot.metrics[1].title, "Gemini Models · Weekly")
        XCTAssertEqual(snapshot.metrics[1].value ?? -1, 50.0, accuracy: 0.01)

        // Extension broker response uses the same CLI output without reading OAuth tokens.
        let extResponse = try await ACPUsageService.shared.fetchAntigravityExtensionResponse(client: spec)
        XCTAssertEqual(extResponse.status, 200)
        let extMetrics = try ACPUsageProvider.antigravity.metrics(from: extResponse.body)
        XCTAssertEqual(extMetrics.map(\.id), ["0:5h", "0:weekly"])
        XCTAssertEqual(extMetrics[0].value ?? -1, 32.0, accuracy: 0.01)
        XCTAssertEqual(extMetrics[1].value ?? -1, 50.0, accuracy: 0.01)

        // Signed-out CLI failure surfaces as sign-in required without falling back to Keychain/OAuth.
        let signedOutSpec = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .binary(path: binary.path, args: ["acp"], env: ["MOCK_SIGNED_OUT": "1"])
        )
        do {
            _ = try await ACPUsageService.shared.fetch(client: signedOutSpec, integration: integration)
            XCTFail("Expected sign-in error")
        } catch ACPUsageFetchError.signIn {
            // Expected
        }
        let signedOutExt = try await ACPUsageService.shared.fetchAntigravityExtensionResponse(client: signedOutSpec)
        XCTAssertEqual(signedOutExt.status, 401)
    }

    @MainActor
    func testAntigravityUsageReconciliationAndSnapshotLookup() {
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let spec = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .binary(path: "/nonexistent/agy", args: ["acp"], env: [:])
        )
        appState.acpClients = [spec]
        appState.reconcileACPUsageIntegrations()

        XCTAssertTrue(appState.supportsACPUsage(for: "\(spec.id)::gemini-4-carbon"))
        let integration = appState.usageDashboard.integrations.first {
            $0.pluginID == "acp-antigravity" && $0.resource == spec.id
        }
        XCTAssertNotNil(integration)
        if let integration {
            let snapshot = UsagePluginSnapshot(
                id: integration.id,
                pluginID: integration.pluginID,
                title: integration.title,
                scope: "Antigravity",
                period: "Current account limits",
                metrics: [
                    .init("0:gemini-5h", "Gemini Models · 5-hour", value: 12.5, unit: "%"),
                    .init("0:gemini-weekly", "Gemini Models · Weekly", value: 4.0, unit: "%")
                ]
            )
            appState.usageDashboard.snapshots = [snapshot]
            XCTAssertEqual(appState.acpUsageSnapshot(for: "\(spec.id)::gemini-4-carbon"), snapshot)
            XCTAssertEqual(appState.acpUsageSnapshot(for: "gemini-4-carbon", clientID: spec.id), snapshot)
        }
    }
}

// Actor-isolated fixture setup keeps production session mutation encapsulated.
extension ACPService {
    func installTestEntry(_ entry: SessionEntry, key: String) {
        sessions[key] = entry
    }
}
