import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

extension CodexTokenUsageTests {
    func testAgentReusesOnlyHealthyMatchingConnections() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "server")
        let script = #"""
        #!/usr/bin/python3
        import json, os, sys
        from pathlib import Path

        turns = 0
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req:
                continue
            method = req['method']
            result = {}
            if method == 'config/read':
                result = {'config': {'features': {'plugins': False},
                          'mcp_servers': {'rxcode-ide': {'command': '/usr/bin/true', 'enabled': True}}}}
            elif method == 'thread/resume':
                if req['params'].get('sandbox') == 'read-only':
                    assert req['params'].get('excludeTurns') is True
                result = {'thread': {'id': req['params']['threadId']}}
                with open('resumes', 'a') as f:
                    print(os.getpid(), file=f)
            elif method == 'mcpServerStatus/list':
                if turns and Path('disconnect').exists():
                    break
                result = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': 'connected'}]}
            elif method == 'turn/start':
                turns += 1
                with open('turns', 'a') as f:
                    print(os.getpid(), file=f)
            print(json.dumps({'id': req['id'], 'result': result}), flush=True)
            if method == 'turn/start':
                print(json.dumps({'method': 'turn/completed', 'params': {'turn': {'status': 'completed'}}}), flush=True)
                print(json.dumps({'method': 'item/agentMessage/delta', 'params': {'delta': 'stale'}}), flush=True)
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = CodexAppServer(executableURL: executable)
        func turn(_ thread: String, model: String = "first", role: AgentToolRole = .mainAgent) async throws {
            let id = UUID()
            let stream = await server.send(
                streamId: id, prompt: "Hello", cwd: directory.path, threadId: thread, model: model,
                permissionMode: .default, planMode: false,
                mcpConfigOverrides: ["-c", #"mcp_servers.rxcode-ide={command="/usr/bin/true"}"#],
                toolRole: role, permissionServer: PermissionServer()
            )
            var result: ResultEvent?
            for await event in stream {
                if case .result(let value) = event { result = value }
                if case .unknown(let line) = event { XCTAssertFalse(line.contains("stale")) }
            }
            let error = await server.consumeStderr(for: id)
            XCTAssertEqual(result?.isError, false, error ?? "Missing result")
            XCTAssertEqual(result?.sessionId, thread)
            await server.finalize(streamId: id)
        }
        try await turn("a")
        try await turn("a")
        try await turn("b")
        try await turn("a", model: "second")
        try Data().write(to: directory.appending(path: "disconnect"))
        try await turn("a", model: "second")
        await server.invalidateAgentConnections()
        try await turn("b", role: .direct)
        try await turn("b", role: .direct)
        let turns = try String(contentsOf: directory.appending(path: "turns"), encoding: .utf8).split(separator: "\n")
        let resumes = try String(contentsOf: directory.appending(path: "resumes"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(turns.count, 7)
        XCTAssertEqual(turns.first, turns.dropFirst().first)
        XCTAssertEqual(Array(turns.dropFirst()), resumes)
        XCTAssertEqual(Set(resumes).count, 6)
        let idleCount = await server.idleAgents.count
        XCTAssertEqual(idleCount, 0)
    }
}
