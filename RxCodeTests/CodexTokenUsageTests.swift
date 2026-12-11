import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

/// Covers Codex JSON-RPC item/token parsing and end-to-end Codex script-based
/// workspace file change detection across multi-message / parallel `exec-*` turns.
final class CodexTokenUsageTests: XCTestCase {

    func testThreadKeepsPluginSettingsWhenDisablingNativeServers() {
        let bridge: JSONValue = ["command": "/usr/bin/nc", "args": ["localhost", "1234"]]
        let servers: JSONValue = [
            "rxcode-ide": bridge,
            "NotionTeam": ["url": "https://example.test/mcp", "tool_timeout_sec": .null],
            "Local.Tools": ["command": "example", "enabled": true]
        ]
        let plugins: JSONValue = [
            "postman@postman": ["enabled": true],
            "existing@disabled": ["enabled": false]
        ]
        let config = CodexAppServer.bridgedThreadConfig(from: ["mcp_servers": servers, "plugins": plugins])
        XCTAssertEqual(config?["plugins"], plugins)
        XCTAssertEqual(config?["mcp_servers"], [
            "rxcode-ide": bridge,
            "NotionTeam": ["url": "https://example.test/mcp", "enabled": false],
            "Local.Tools": ["command": "example", "enabled": false]
        ])
        XCTAssertNil(CodexAppServer.bridgedThreadConfig(from: ["mcp_servers": [:]]))
    }

    func testMainAgentRequiresAnIsolatedConnectedBridgeAcrossInventoryPages() throws {
        let bridge: JSONValue = ["name": "rxcode-ide", "runtimeStatus": "connected"]
        let disabled: JSONValue = ["name": "optional", "runtimeStatus": "disabled"]
        var inventory = CodexAppServer.BridgedMCPInventory()
        XCTAssertEqual(try inventory.advance(after: ["data": [bridge], "nextCursor": "page2"], cwd: "/tmp"), .nextPage("page2"))
        XCTAssertEqual(try inventory.advance(after: ["data": [disabled]], cwd: "/tmp"), .ready)
        var rejected = CodexAppServer.BridgedMCPInventory()
        _ = try rejected.advance(after: ["data": [bridge], "nextCursor": "page2"], cwd: "/tmp")
        XCTAssertThrowsError(try rejected.advance(after: [
            "data": [["name": "late-entry", "runtimeStatus": "connected"]]
        ], cwd: "/tmp"))
        for page: JSONValue in [
            ["data": [disabled]],
            ["data": [["name": "rxcode-ide", "runtimeStatus": "failed"]]],
            ["data": [bridge, ["name": "postman-mcp", "runtimeStatus": "connected"]]],
            ["data": [["name": "rxcode-ide", "pluginId": "external", "runtimeStatus": "connected"]]],
            ["data": [["name": "postman-mcp", "runtimeStatus": "starting"]]]
        ] {
            var check = CodexAppServer.BridgedMCPInventory()
            XCTAssertThrowsError(try check.advance(after: page, cwd: "/tmp"))
        }
    }

    func testMissingRolloutIsRecognizedForResumeFallback() {
        XCTAssertTrue(CodexAppServer.isMissingRollout(["message": "no rollout found for thread id 01a264a8"]))
        XCTAssertFalse(CodexAppServer.isMissingRollout(["message": "permission denied"]))
        XCTAssertFalse(CodexAppServer.isMissingRollout(nil))
        XCTAssertFalse(CodexAppServer.isMissingRollout(.null))
    }

    func testInventoryWaitsForAStartingBridge() throws {
        let starting: JSONValue = ["name": "rxcode-ide", "runtimeStatus": "starting"]
        let connected: JSONValue = ["name": "rxcode-ide", "runtimeStatus": "connected"]
        var inventory = CodexAppServer.BridgedMCPInventory()
        XCTAssertEqual(try inventory.advance(after: ["data": [starting], "nextCursor": "page2"], cwd: "/tmp"), .nextPage("page2"))
        XCTAssertEqual(try inventory.advance(after: ["data": []], cwd: "/tmp"), .retry)
        // Pagination restarts after a retry, so the same cursor is accepted again.
        XCTAssertEqual(try inventory.advance(after: ["data": [connected], "nextCursor": "page2"], cwd: "/tmp"), .nextPage("page2"))
        XCTAssertEqual(try inventory.advance(after: ["data": []], cwd: "/tmp"), .ready)

        var stuck = CodexAppServer.BridgedMCPInventory()
        for _ in 0..<CodexAppServer.BridgedMCPInventory.maxRetries {
            XCTAssertEqual(try stuck.advance(after: ["data": [starting]], cwd: "/tmp"), .retry)
        }
        XCTAssertThrowsError(try stuck.advance(after: ["data": [starting]], cwd: "/tmp"))
    }

    func testMCPLaunchOverridesDisablesRemotePluginsAndPipelinesPluginReads() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "server")
        let script = #"""
        #!/usr/bin/python3
        import json
        import sys

        if "features.apps=false" not in sys.argv or "features.remote_plugin=false" not in sys.argv:
            sys.exit(2)

        pending_reads = []
        mcp_by_plugin = {
            "first": ["server-a"],
            "second": [],
            "third": ["server-b"],
        }

        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req:
                continue
            method = req["method"]
            if method == "initialize":
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
            elif method == "config/read":
                result = {
                    "config": {
                        "features": {"plugins": True, "remote_plugin": False},
                        "mcp_servers": {
                            "rxcode-ide": {"command": "/usr/bin/true", "enabled": True},
                            "native": {"url": "https://example.test/mcp", "enabled": True},
                        },
                    }
                }
                print(json.dumps({"id": req["id"], "result": result}), flush=True)
            elif method == "plugin/installed":
                result = {
                    "marketplaces": [
                        {
                            "name": "local",
                            "path": "/tmp/marketplace.json",
                            "plugins": [
                                {"id": "first@local", "name": "first", "enabled": True},
                                {"id": "second@local", "name": "second", "enabled": True},
                                {"id": "third@local", "name": "third", "enabled": True},
                                {"id": "off@local", "name": "off", "enabled": False},
                            ],
                        }
                    ],
                    "marketplaceLoadErrors": [],
                }
                print(json.dumps({"id": req["id"], "result": result}), flush=True)
            elif method == "plugin/read":
                pending_reads.append(req)
                if len(pending_reads) == 3:
                    for item in reversed(pending_reads):
                        name = item["params"]["pluginName"]
                        print(json.dumps({
                            "id": item["id"],
                            "result": {"plugin": {"mcpServers": mcp_by_plugin[name]}},
                        }), flush=True)
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let server = CodexAppServer(executableURL: executable)
        let overrides = try await server.mcpLaunchOverrides(
            binary: executable.path,
            cwd: directory.path,
            overrides: ["-c", #"mcp_servers.rxcode-ide={command="/usr/bin/true"}"#]
        )

        XCTAssertTrue(overrides.contains("features.apps=false"))
        XCTAssertTrue(overrides.contains("features.remote_plugin=false"))
        XCTAssertTrue(overrides.contains(
            #"plugins={"first@local"={"mcp_servers"={"server-a"={"enabled"=false}}},"third@local"={"mcp_servers"={"server-b"={"enabled"=false}}}}"#
        ))
    }

    func testLateInventoryEntryPreventsSendingThePrompt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "server")
        let script = #"""
        #!/usr/bin/python3
        import json
        from pathlib import Path
        import sys

        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req:
                continue
            method = req['method']
            if method == 'config/read':
                result = {'config': {'features': {'plugins': False},
                          'mcp_servers': {'rxcode-ide': {'command': '/usr/bin/true', 'enabled': True}}}}
            elif method == 'thread/start':
                result = {'thread': {'id': 'fixture-thread'}}
            elif method == 'mcpServerStatus/list':
                if req['params'].get('cursor') == 'next':
                    result = {'data': [{'name': 'late-native', 'runtimeStatus': 'connected'}]}
                else:
                    result = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': 'connected'}], 'nextCursor': 'next'}
            elif method == 'turn/start':
                Path('unexpected-prompt').touch()
                break
            else:
                result = {}
            print(json.dumps({'id': req['id'], 'result': result}), flush=True)
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = CodexAppServer(executableURL: executable)
        let streamID = UUID()
        let stream = await server.send(
            streamId: streamID, prompt: "Never send this fixture prompt", cwd: directory.path,
            threadId: nil, model: nil, permissionMode: .default, planMode: false,
            mcpConfigOverrides: ["-c", #"mcp_servers.rxcode-ide={command="/usr/bin/true"}"#],
            permissionServer: PermissionServer()
        )
        var result: ResultEvent?
        for await event in stream {
            if case .result(let value) = event { result = value }
        }
        let error = await server.consumeStderr(for: streamID)
        XCTAssertTrue(error?.contains("Unexpected MCP connection state for late-native") == true)
        XCTAssertTrue(result?.isError == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "unexpected-prompt").path))
    }

    func testStartupRejectionsFinishTheTurnWhileTheServerIsStillOpen() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let errorMessage = "Workspace access denied"
        let nativeID = UUID().uuidString
        for (requestID, method, resumeID) in [(1, "initialize", nil as String?), (2, "thread/start", nil),
                                              (2, "thread/resume", nativeID), (3, "turn/start", nil)] {
            let executable = directory.appending(path: "server")
            var script = ["#!/bin/zsh", "IFS= read -r request || exit 1"]
            if requestID >= 2 {
                script += [#"echo '{"id":1,"result":{}}'"#, "IFS= read -r notification || exit 1", "IFS= read -r request || exit 1"]
            }
            if requestID == 3 {
                script += [#"echo '{"id":2,"result":{"thread":{"id":"\#(nativeID)"}}}'"#, "IFS= read -r request || exit 1"]
            }
            script += [#"echo '{"id":\#(requestID),"error":{"code":-32000,"message":"\#(errorMessage)"}}'"#,
                       "while IFS= read -r -t 5 request; do :; done"]
            try script.joined(separator: "\n").write(to: executable, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let server = CodexAppServer(executableURL: executable)
            let streamID = UUID()
            let events = await server.send(streamId: streamID, prompt: "Hello", cwd: directory.path,
                                           threadId: resumeID, model: nil, permissionMode: .default,
                                           planMode: false, permissionServer: PermissionServer())
            var results: [ResultEvent] = []
            for await event in events {
                if case .result(let result) = event { results.append(result) }
            }
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(results.first?.isError, true)
            XCTAssertEqual(results.first?.sessionId, requestID == 3 || resumeID != nil ? nativeID : "")
            let stderr = await server.consumeStderr(for: streamID)
            XCTAssertEqual(stderr, "Codex \(method) failed in \(directory.path): \(errorMessage)")
            let pid = await server.rootPid(for: streamID)
            XCTAssertNil(pid)
        }
    }

    func testSteerWaitsForCodexToAcceptOrRejectTheInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "server")
        let script = #"""
        #!/bin/zsh
        IFS= read -r request || exit 1
        echo '{"id":1,"result":{}}'
        IFS= read -r notification || exit 1
        IFS= read -r request || exit 1
        echo '{"id":2,"result":{"thread":{"id":"test-thread"}}}'
        IFS= read -r request || exit 1
        echo '{"id":3,"result":{}}'
        echo '{"method":"turn/started","params":{"turn":{"id":"test-turn"}}}'
        echo '{"method":"item/agentMessage/delta","params":{"delta":"Ready"}}'
        IFS= read -r -t 5 request || exit 1
        first_id=$(printf '%s' "$request" | /usr/bin/sed -E 's/.*"id":([0-9]+).*/\1/')
        printf '{"id":%s,"error":{"code":-32000,"message":"Turn no longer accepts input"}}\n' "$first_id"
        IFS= read -r -t 5 request || exit 1
        second_id=$(printf '%s' "$request" | /usr/bin/sed -E 's/.*"id":([0-9]+).*/\1/')
        [[ "$first_id" != "$second_id" ]] || exit 1
        printf '{"id":%s,"result":{"turnId":"test-turn"}}\n' "$second_id"
        echo '{"method":"turn/completed","params":{"turn":{"id":"test-turn"}}}'
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = CodexAppServer(executableURL: executable)
        let streamID = UUID()
        let events = await server.send(streamId: streamID, prompt: "Start", cwd: directory.path,
                                       threadId: nil, model: nil, permissionMode: .default,
                                       planMode: false, permissionServer: PermissionServer())
        var receivedReady = false
        for await event in events {
            guard case .unknown(let raw) = event, raw.contains("Ready") else { continue }
            receivedReady = true
            let rejected = await server.steer(streamId: streamID, prompt: "First follow-up")
            let accepted = await server.steer(streamId: streamID, prompt: "Second follow-up")
            XCTAssertFalse(rejected)
            XCTAssertTrue(accepted)
        }
        XCTAssertTrue(receivedReady)
    }

    func testRateLimitReadWaitsForTheAccountResponse() async throws {
        let usage = try await readRateLimits(replies: [
            #"{"id":1,"result":{}}"#,
            #"{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":null,"secondary":null}}}"#,
            #"{"id":99,"error":{"message":"unrelated"}}"#,
            #"{"id":"2","result":{"rateLimitsByLimitId":{"codex":{"secondary":{"usedPercent":37,"windowDurationMins":10080,"resetsAt":2000000000}}}}}"#
        ])
        XCTAssertEqual(usage.sevenDayPercent, 37)
        XCTAssertFalse(usage.hasFiveHourLimit)
    }

    func testRateLimitReadFinishesOnHandshakeAndAccountErrorsWithStdoutStillOpen() async throws {
        for id in [1, 2] {
            var replies = id == 1 ? [] : [#"{"id":1,"result":{}}"#]
            replies.append(#"{"id":\#(id),"error":{"code":-32000,"message":"Request rejected"}}"#)
            do {
                _ = try await readRateLimits(replies: replies, expectedMethods: id == 1
                    ? ["initialize"] : ["initialize", "initialized", "account/rateLimits/read"])
                XCTFail("Expected the error for request \(id)")
            } catch CodexAppServer.CodexError.rateLimitsFailed(let detail) {
                XCTAssertEqual(detail, "Request rejected")
            }
        }
    }

    func testRateLimitReadTimesOutWhenTheServerStaysSilent() async throws {
        do {
            _ = try await readRateLimits(replies: [], expectedMethods: ["initialize"], timeout: .milliseconds(100))
            XCTFail("Expected the usage request to time out")
        } catch CodexAppServer.CodexError.rateLimitsFailed(let detail) {
            XCTAssertEqual(detail, "The app server timed out.")
        }
    }

    func testUsageLaunchCanReadPathWhenTheShellKeepsStdoutOpen() async throws {
        let shell = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: shell) }
        let script = """
        #!/bin/sh
        echo 'Loading shell profile'
        export PATH='/Example Tools/bin:/usr/bin:/bin'
        eval "$2"
        exec /bin/sleep 20
        """
        try script.write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        let start = ContinuousClock.now
        let path = await ShellPathResolver.readLoginShellPath(executable: shell.path, timeout: .seconds(3))
        XCTAssertEqual(path, "/Example Tools/bin:/usr/bin:/bin")
        XCTAssertLessThan(start.duration(to: .now), .seconds(10))
    }

    private func readRateLimits(
        replies: [String],
        expectedMethods: [String] = ["initialize", "initialized", "account/rateLimits/read"],
        timeout: Duration = .seconds(2)
    ) async throws -> RateLimitUsage {
        let stdin = Pipe(), stdout = Pipe()
        for reply in replies {
            try stdout.fileHandleForWriting.write(contentsOf: Data((reply + "\n").utf8))
        }
        defer {
            try? stdout.fileHandleForWriting.close()
            try? stdin.fileHandleForWriting.close()
            let requests = String(decoding: stdin.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let methods = requests.split(separator: "\n").compactMap { CodexAppServer.decodeObject(String($0))?["method"]?.stringValue }
            XCTAssertEqual(methods, expectedMethods)
        }
        return try await CodexAppServer().readRateLimits(
            stdin: stdin.fileHandleForWriting, stdout: stdout.fileHandleForReading, timeout: timeout
        )
    }

    func testGeneratedImageOutputPreservesSavedPathWithoutBase64() throws {
        let output = CodexAppServer.imageGenerationOutput(from: [
            "type": .string("imageGeneration"), "savedPath": .string("/tmp/generated image.png"),
            "result": .string("large-image-payload"), "status": .string("completed")
        ])
        let object = try JSONDecoder().decode([String: JSONValue].self, from: Data(output.utf8))
        XCTAssertEqual(object["savedPath"], .string("/tmp/generated image.png"))
        XCTAssertNil(object["result"])
    }

    func testGeneratedImageOutputPersistsBase64WhenNoSavedPathExists() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = Data("image bytes".utf8)
        let output = CodexAppServer.imageGenerationOutput(from: [
            "type": .string("imageGeneration"), "result": .string(bytes.base64EncodedString()),
            "status": .string("completed")
        ], directory: directory)
        let object = try JSONDecoder().decode([String: JSONValue].self, from: Data(output.utf8))
        guard case .string(let path) = object["savedPath"] else {
            return XCTFail("Expected a saved generated image path")
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        XCTAssertNil(object["result"])
    }

    func testFailedImageGenerationPreservesFailureWithoutCreatingAFile() throws {
        let output = CodexAppServer.toolOutput(from: [
            "type": .string("imageGeneration"), "result": .string(""),
            "status": .string("failed"), "failure": .object(["type": .string("usageLimitExceeded")])
        ])
        let object = try JSONDecoder().decode([String: JSONValue].self, from: Data(output.utf8))
        XCTAssertNotNil(object["failure"])
        XCTAssertNil(object["savedPath"])
        XCTAssertNil(object["result"])
    }

    func testCommandExecutionParsingExtractsAggregatedOutputAndIgnoresReasoningItems() async {
        let server = CodexAppServer()
        let execName = await server.toolName(from: [
            "id": .string("exec-1"),
            "type": .string("commandExecution"),
            "command": .string("/bin/zsh -lc 'git status --short'"),
        ])
        let reasoningName = await server.toolName(from: [
            "id": .string("rs_123"),
            "type": .string("reasoning"),
            "summary": .array([.string("Inspecting files")]),
        ])
        XCTAssertEqual(execName, "Bash")
        XCTAssertEqual(reasoningName, "message")

        let rawItem: [String: JSONValue] = [
            "id": .string("exec-1"),
            "type": .string("commandExecution"),
            "command": .string("/bin/zsh -lc 'python3 update.py'"),
            "cwd": .string("/repo"),
            "aggregatedOutput": .string("updated 2 files\n"),
            "status": .string("completed"),
        ]
        XCTAssertEqual(CodexAppServer.toolOutput(from: rawItem), "updated 2 files\n")

        let sanitized = CodexAppServer.sanitizedToolInput(from: rawItem)
        XCTAssertEqual(sanitized["command"], .string("/bin/zsh -lc 'python3 update.py'"))
        XCTAssertEqual(sanitized["cwd"], .string("/repo"))
        XCTAssertNil(sanitized["aggregatedOutput"])
    }

    func testBundledComputerUseEmitsWindowsFromAccessibilityState() async {
        // Real Codex output puts app instructions before the header.
        let item = computerUseItem(surface: [
            "kind": .string("computerUse"),
            "app": .object(["kind": .string("appId"), "appId": .string("com.google.Chrome")]),
        ], content: [
            .object(["type": .string("text"), "text": .string("<app_specific_instructions>\n## Browser Computer Use\n</app_specific_instructions>\nWindow: \"Who's using Chrome?\", App: Google Chrome.\n0 standard window")]),
        ])
        var unrelated = item
        unrelated.removeValue(forKey: "pluginId")
        var failed = item
        failed["status"] = .string("failed")

        let (events, continuation) = AsyncStream<StreamEvent>.makeStream()
        let server = CodexAppServer()
        await server.emitToolCompletion(item: unrelated, continuation: continuation)
        await server.emitToolCompletion(item: failed, continuation: continuation)
        await server.emitToolCompletion(item: item, continuation: continuation)
        continuation.finish()

        var windows: [ComputerUseMonitorWindow] = []
        for await event in events {
            if case .computerUseWindows(let observed) = event { windows += observed }
        }
        XCTAssertEqual(windows.map(\.id), [.native(appID: "com.google.Chrome")])
        XCTAssertEqual(windows.first?.title, "Who's using Chrome?")
        XCTAssertEqual(windows.first?.appName, "Google Chrome")
        XCTAssertEqual(windows.first?.nativeTarget, ComputerUseNativeWindowTarget(appID: "com.google.Chrome", windowTitle: "Who's using Chrome?"))
    }

    func testComputerUseDiffAndNestedResultsKeepTheKnownAppName() throws {
        let surface: [String: JSONValue] = [
            "kind": .string("computerUse"),
            "app": .object(["kind": .string("appId"), "appId": .string("com.apple.dt.Xcode")]),
        ]
        let full = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string("Window: \"RxCode\", App: Xcode.\n0 standard window")]),
        ])).first)
        let diff = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string("The following is a diff from the previous accessibility tree for Window: \"RxCode — Build\" with ~ and + representing changed and added elements, respectively.")]),
        ])).first)
        let nestedJSON = #"{"content":[{"type":"text","text":"There has been no change in the accessibility tree for Window: \"RxCode — Build\"."}]}"#
        let nested = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string(nestedJSON)]),
        ])).first)
        let headerless = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string("clicked")]),
        ])).first)

        XCTAssertEqual(diff.windowTitle, "RxCode — Build")
        XCTAssertNil(diff.appName)
        XCTAssertEqual(nested.windowTitle, "RxCode — Build")
        XCTAssertNil(headerless.windowTitle)

        let merged = full.updated(with: diff).updated(with: nested).updated(with: headerless)
        XCTAssertEqual(merged.id, .native(appID: "com.apple.dt.Xcode"))
        XCTAssertEqual(merged.title, "RxCode — Build")
        XCTAssertEqual(merged.appName, "Xcode")
        XCTAssertEqual(merged.windowTitle, "RxCode — Build")
    }

    func testComputerUseBrowserPreviewReadsTheInlineScreenshot() throws {
        let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let item = computerUseItem(surface: [
            "kind": .string("browserUse"),
            "browserId": .string("browser-1"),
            "screenshot": .object([
                "tabId": .string("tab-2"),
                "pageUrl": .string("https://example.com/page"),
                "url": .string("data:image/png;base64,\(pixel)"),
            ]),
        ])

        let window = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: item).first)
        XCTAssertEqual(window.id, .browser(browserID: "browser-1", tabID: "tab-2"))
        XCTAssertEqual(window.title, "example.com")
        XCTAssertEqual(window.preview?.width, 1)
        XCTAssertNil(window.nativeTarget)
    }

    private func computerUseItem(surface: [String: JSONValue], content: [JSONValue] = []) -> [String: JSONValue] {
        [
            "id": .string("tool-1"),
            "type": .string("mcpToolCall"),
            "server": .string("cua_repl"),
            "tool": .string("js"),
            "pluginId": .string("unified-computer-use@openai-bundled"),
            "status": .string("completed"),
            "result": .object([
                "_meta": .object(["codex/toolSurface": .object(surface)]),
                "content": .array(content),
            ]),
        ]
    }

    @MainActor
    func testCodexOverlappingScriptExecutionsAcrossSplitMessagesRecordFileChanges() async throws {
        let repoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-codex-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repoURL) }

        func git(_ arguments: String...) async throws {
            if let error = await GitHelper.runWithError(arguments, at: repoURL.path) {
                throw AppError.streamFailed(error)
            }
        }
        try await git("init", "-q")
        let mapsDir = repoURL.appendingPathComponent("src/maps", isDirectory: true)
        try FileManager.default.createDirectory(at: mapsDir, withIntermediateDirectories: true)
        let trackedFile = mapsDir.appendingPathComponent("studio.ts")
        let generatedFile = mapsDir.appendingPathComponent("generated.ts")
        try "export const mapVersion = 1\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        try await git("add", ".")
        try await git("-c", "user.email=test@rxcode.local", "-c", "user.name=RxCode Test",
                      "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "seed")

        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let backend = MockAgentBackend(provider: .codex)
        appState.agentBackendOverrides[.codex] = backend

        let project = Project(name: "MaoStudio", path: repoURL.path)
        appState.projects = [project]

        let codexSessionId = "codex-thread-\(UUID().uuidString)"
        let wrappedPy = """
        /bin/zsh -lc "python3 - <<'PY'
        from pathlib import Path
        Path('src/maps/studio.ts').write_text('export const mapVersion = 2\\n')
        Path('src/maps/generated.ts').write_text('export const generated = true\\n')
        PY"
        """
        let repoPath = repoURL.path

        await backend.enqueueScript([
            .systemInit(sessionId: codexSessionId, delay: 0.01),
            // 1. Start `exec-1` (Codex commandExecution with initially sparse input, populated at completion).
            MockAgentBackend.Step(
                delay: 0.02,
                event: .assistant(AssistantMessage(
                    id: "exec-1",
                    role: "assistant",
                    content: [.toolUse(id: "exec-1", name: "Bash", input: [
                        "type": .string("commandExecution"),
                        "command": .string(wrappedPy),
                        "cwd": .string(repoPath),
                    ])],
                    usage: nil
                ))
            ),
            // 2. Start parallel read-only `exec-2` and complete `exec-2` first -> sets `needsNewMessage = true`.
            MockAgentBackend.Step(
                delay: 0.04,
                event: .assistant(AssistantMessage(
                    id: "exec-2",
                    role: "assistant",
                    content: [.toolUse(id: "exec-2", name: "Bash", input: [
                        "type": .string("commandExecution"),
                        "command": .string("/bin/zsh -lc 'git status --short'"),
                        "cwd": .string(repoPath),
                    ])],
                    usage: nil
                ))
            ),
            MockAgentBackend.Step(
                delay: 0.02,
                event: .user(UserMessage(
                    toolUseId: "exec-2",
                    content: "",
                    isError: false
                ))
            ),
            // 3. Emit assistant commentary AFTER `exec-2` completed -> splits into a NEW `ChatMessage` bubble
            //    while `exec-1` in the EARLIER bubble is still running (`result == nil`)!
            .assistantText("Updating studio maps via Python script…", delay: 0.04),
            // 4. Apply the script's file changes while `exec-1` is active, then emit
            //    Codex's completion `toolCallInput` sync + `UserMessage` result for `exec-1`.
            MockAgentBackend.Step(
                delay: 0.05,
                event: .toolCallInput(id: "exec-1", input: [
                    "type": .string("commandExecution"),
                    "command": .string(wrappedPy),
                    "cwd": .string(repoPath),
                    "status": .string("completed"),
                ]),
                sideEffect: {
                    // The tracker seeds its Git baseline asynchronously after the turn starts.
                    let registration = await MainActor.run { appState.shellTrackerBeginTasks.values.first }
                    await registration?.value
                    try "export const mapVersion = 2\n".write(to: trackedFile, atomically: true, encoding: .utf8)
                    try "export const generated = true\n".write(to: generatedFile, atomically: true, encoding: .utf8)
                }
            ),
            MockAgentBackend.Step(
                delay: 0.02,
                event: .user(UserMessage(
                    toolUseId: "exec-1",
                    content: "updated maps\n",
                    isError: false
                ))
            ),
            .assistantText("Done updating maps.", delay: 0.04),
            .result(sessionId: codexSessionId, delay: 0.02),
        ], forCwd: repoPath)

        let outcome = try await appState.sendCrossProject(
            projectId: project.id,
            threadId: nil,
            prompt: "Update mao studio maps",
            agentProvider: .codex,
            waitForResponse: true,
            timeoutSeconds: 45,
            includeIDEMCP: false
        )

        guard outcome.done, outcome.error == nil else {
            XCTFail(outcome.error ?? "The mock Codex turn did not complete")
            return
        }
        let threadKey = outcome.threadId
        await appState.awaitPendingShellDetections(for: threadKey)

        // Verify ThreadStore recorded both script-modified and script-created files for "This thread".
        let recordedEdits = appState.threadStore.fetchFileEdits(sessionId: threadKey)
        let recordedNames = Set(recordedEdits.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        XCTAssertEqual(recordedNames, ["studio.ts", "generated.ts"])

        let studioEdit = try XCTUnwrap(recordedEdits.first { $0.path.hasSuffix("src/maps/studio.ts") })
        XCTAssertFalse(studioEdit.containsWrite)
        XCTAssertEqual(studioEdit.originalContent, "export const mapVersion = 1\n")
        XCTAssertEqual(studioEdit.modifiedContent, "export const mapVersion = 2\n")

        let generatedEdit = try XCTUnwrap(recordedEdits.first { $0.path.hasSuffix("src/maps/generated.ts") })
        XCTAssertTrue(generatedEdit.containsWrite)
        XCTAssertEqual(generatedEdit.modifiedContent, "export const generated = true\n")

        // Verify `exec-1` survived the mid-turn message split, retained its result, and received inline chat diffs!
        let allTools = (appState.sessionStates[threadKey]?.messages ?? []).flatMap(\.toolCalls)
        let exec1 = try XCTUnwrap(allTools.first { $0.id == "exec-1" })
        XCTAssertEqual(exec1.result, "updated maps\n")
        let inlineChangedNames = Set(exec1.detectedShellFileChanges.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        XCTAssertEqual(inlineChangedNames, ["studio.ts", "generated.ts"])
    }

    private func breakdown(input: Int, cached: Int, output: Int, reasoning: Int = 0) -> JSONValue {
        .object([
            "totalTokens": .number(Double(input + output)),
            "inputTokens": .number(Double(input)),
            "cachedInputTokens": .number(Double(cached)),
            "outputTokens": .number(Double(output)),
            "reasoningOutputTokens": .number(Double(reasoning)),
        ])
    }

    private func params(total: JSONValue, last: JSONValue) -> [String: JSONValue] {
        [
            "threadId": .string("thread-1"),
            "turnId": .string("turn-1"),
            "tokenUsage": .object([
                "total": total,
                "last": last,
                "modelContextWindow": .number(272_000),
            ]),
        ]
    }

    func testBreakdownSplitsCachedInputAndDoesNotDoubleCountReasoning() throws {
        let parsed = try XCTUnwrap(CodexAppServer.tokenUsageBreakdowns(from: params(
            total: breakdown(input: 1_000, cached: 800, output: 150, reasoning: 50),
            last: breakdown(input: 1_000, cached: 800, output: 150, reasoning: 50)
        )))
        XCTAssertEqual(parsed.total.inputTokens, 200)
        XCTAssertEqual(parsed.total.cacheReadInputTokens, 800)
        XCTAssertEqual(parsed.total.outputTokens, 150)
        XCTAssertEqual(parsed.total.cacheCreationInputTokens, 0)
    }

    func testTurnUsageIsDeltaFromPreTurnBaseline() throws {
        // Earlier turns already accrued 5,000 input (4,000 cached) / 300 output.
        let first = try XCTUnwrap(CodexAppServer.tokenUsageBreakdowns(from: params(
            total: breakdown(input: 6_000, cached: 4_500, output: 400),
            last: breakdown(input: 1_000, cached: 500, output: 100)
        )))
        let baseline = try XCTUnwrap(CodexAppServer.usageDelta(from: first.last, to: first.total))
        let second = try XCTUnwrap(CodexAppServer.tokenUsageBreakdowns(from: params(
            total: breakdown(input: 7_500, cached: 5_500, output: 600),
            last: breakdown(input: 1_500, cached: 1_000, output: 200)
        )))

        let turn = try XCTUnwrap(CodexAppServer.usageDelta(from: baseline, to: second.total))
        XCTAssertEqual(turn.inputTokens, 1_000)
        XCTAssertEqual(turn.cacheReadInputTokens, 1_500)
        XCTAssertEqual(turn.outputTokens, 300)
    }

    func testUsageDeltaIsNilWhenNothingAccrued() {
        let usage = CodexAppServer.codexUsageBreakdown([
            "inputTokens": .number(10), "outputTokens": .number(5),
        ])
        XCTAssertNil(CodexAppServer.usageDelta(from: usage, to: usage))
    }
}
