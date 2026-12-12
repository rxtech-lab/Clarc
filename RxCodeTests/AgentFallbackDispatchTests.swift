import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class AgentFallbackDispatchTests: XCTestCase {
    func testOrderedAttemptsShareOneLogicalTurnAndRestorePrimary() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        var agent = AgentProfile(name: "Coordinator", agent: .init(provider: .codex, model: "primary"))
        let cwd = FileManager.default.temporaryDirectory.path
        agent.workingDirectory = cwd
        agent.fallbackModels = [
            AgentModel(provider: .codex, id: "primary", displayName: "Duplicate"),
            AgentModel(provider: .codex, id: "backup", displayName: "Second"),
            AgentModel(provider: .flowcy, id: "cloud", displayName: "Cloud"),
            AgentModel(provider: .claudeCode, id: "third", displayName: "Third")
        ]
        state.agentProfiles = [agent]
        let codex = MockAgentBackend(provider: .codex)
        let flowcy = MockAgentBackend(provider: .flowcy)
        let claude = MockAgentBackend(provider: .claudeCode)
        state.agentBackendOverrides = [.codex: codex, .flowcy: flowcy, .claudeCode: claude]
        let native = UUID().uuidString
        let secondID = UUID().uuidString
        let failure = MockAgentBackend.Step(delay: 0, event: .user(.init(toolUseId: nil, content: "server_overloaded", isError: true)))
        for _ in 0..<2 {
            await codex.enqueueScript([.systemInit(sessionId: native), .userReplay("Check"), failure,
                                       .result(sessionId: native, isError: true)], forCwd: cwd)
        }
        await flowcy.enqueueScript([failure, .result(sessionId: "", isError: true)], forCwd: cwd)
        await claude.enqueueScript([.systemInit(sessionId: secondID), .assistantText("Ready"),
                                    .result(sessionId: secondID)], forCwd: cwd)
        let result = try await state.sendCrossProject(projectId: agent.id, threadId: nil, prompt: "Check",
                                                      timeoutSeconds: 8, includeIDEMCP: false)
        XCTAssertNil(result.error)
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.threadId, native)
        let first = await codex.receivedRequests
        let cloud = await flowcy.receivedRequests
        let last = await claude.receivedRequests
        XCTAssertEqual(first.map(\.model), ["primary", "backup"])
        XCTAssertEqual(first.map(\.hasFallbackModel), [true, true])
        XCTAssertEqual(cloud.map(\.model), ["cloud"])
        XCTAssertEqual(cloud.first?.toolPolicy.role, .mainAgent)
        XCTAssertTrue(cloud.first?.prompt.contains(agent.name) == true)
        XCTAssertEqual(last.map(\.model), ["third"])
        XCTAssertNil(last.first?.sessionId)
        XCTAssertEqual(Set((first + cloud + last).map(\.streamId)).count, 4)
        XCTAssertEqual(last.first?.hasFallbackModel, false)
        let messages = state.stateForSession(native).messages
        XCTAssertEqual(messages.filter { $0.role == .user }.count, 1)
        XCTAssertFalse(messages.contains { $0.isError })
        XCTAssertTrue(messages.contains { $0.content == "Ready" })
        await codex.enqueueScript([.systemInit(sessionId: native), .result(sessionId: native)], forCwd: cwd)
        _ = try await state.sendCrossProject(projectId: agent.id, threadId: native, prompt: "Again",
                                             timeoutSeconds: 8, includeIDEMCP: false)
        let next = await codex.receivedRequests
        XCTAssertEqual(next.last?.model, "primary")
    }

    func testACPAsPrimaryAndOnlyFallbackAfterCodex429() async throws {
        for primary in [AgentProvider.acp, .codex] {
            let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
            let cwd = FileManager.default.temporaryDirectory.path
            let model = AgentModel(provider: .acp, id: "antigravity::gemini-4-neon", displayName: "Gemini 4 Neon")
            var agent = AgentProfile(name: "Coordinator", agent: .init(
                provider: primary, model: primary == .acp ? model.id : "primary"
            ))
            agent.workingDirectory = cwd
            if primary == .codex { agent.fallbackModels = [model] }
            state.agentProfiles = [agent]
            state.acpClients = [.init(id: "antigravity", displayName: "Antigravity",
                                      launch: .binary(path: "/usr/bin/false", args: [], env: [:]))]
            let codex = MockAgentBackend(provider: .codex)
            let acp = MockAgentBackend(provider: .acp)
            state.agentBackendOverrides = [.codex: codex, .acp: acp]
            let codexID = UUID().uuidString
            let acpID = UUID().uuidString
            await codex.enqueueScript([.systemInit(sessionId: codexID),
                .init(delay: 0, event: .user(.init(toolUseId: nil, content: "HTTP 429", isError: true))),
                .result(sessionId: codexID, isError: true)], forCwd: cwd)
            await acp.enqueueScript([.systemInit(sessionId: acpID), .assistantText("Ready"),
                                     .result(sessionId: acpID)], forCwd: cwd)

            let result = try await state.sendCrossProject(projectId: agent.id, threadId: nil, prompt: "Check",
                                                          timeoutSeconds: 8, includeIDEMCP: false)
            XCTAssertNil(result.error)
            XCTAssertEqual(result.threadId, primary == .codex ? codexID : acpID)
            let first = await codex.receivedRequests
            XCTAssertEqual(first.map(\.hasFallbackModel), primary == .codex ? [true] : [])
            let requests = await acp.receivedRequests
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.toolPolicy.role, .mainAgent)
            XCTAssertEqual(request.acpSpec?.id, "antigravity")
            XCTAssertEqual(request.model, "gemini-4-neon")
            XCTAssertNil(request.sessionId)
            let messages = state.stateForSession(result.threadId).messages
            XCTAssertEqual(messages.filter { $0.role == .user }.count, 1)
            XCTAssertTrue(messages.contains { $0.content == "Ready" })
            XCTAssertFalse(messages.contains { $0.isError })
        }
    }

    func testOverloadAfterTextDoesNotReplay() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        var agent = AgentProfile(name: "Coordinator", agent: .init(provider: .codex, model: "primary"))
        agent.workingDirectory = FileManager.default.temporaryDirectory.path
        agent.fallbackModels = [AgentModel(provider: .codex, id: "backup", displayName: "Second")]
        state.agentProfiles = [agent]
        let backend = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = backend
        let id = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: id), .assistantText("Starting"),
            .init(delay: 0, event: .user(.init(toolUseId: nil, content: "server_overloaded", isError: true))),
            .result(sessionId: id, isError: true)], forCwd: FileManager.default.temporaryDirectory.path)
        let result = try await state.sendCrossProject(projectId: agent.id, threadId: nil, prompt: "Check",
                                                      timeoutSeconds: 8, includeIDEMCP: false)
        XCTAssertEqual(result.error, "server_overloaded")
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.count, 1)
    }

    func testCodexNestedError() throws {
        let error = CodexAppServer.turnFailure(["error": .object([
            "message": .string("Retrying"), "codexErrorInfo": .string("serverOverloaded")
        ])])
        XCTAssertTrue(AgentFallback.isUnavailable(try XCTUnwrap(error)))
    }
}

extension AgentFallbackDispatchTests {
    func testCodexYieldsOverloadOnlyBeforeWorkAndWithBackup() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "server")
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        def send(obj):
            print(json.dumps(obj), flush=True)
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req:
                continue
            method = req['method']
            result = {'thread': {'id': 'fixture'}} if method == 'thread/start' else {}
            send({'id': req['id'], 'result': result})
            if method == 'turn/start':
                send({'method':'item/started', 'params':{'item':{'type':'userMessage', 'id':'prompt'}}})
                if 'started' in line:
                    send({'method':'item/agentMessage/delta','params':{'delta':'already working'}})
                info = {'responseTooManyFailedAttempts': {'httpStatusCode':429}} if 'limited' in line else 'serverOverloaded'
                send({'method':'error','params':{'willRetry':True,'error':{'message':'Retrying','codexErrorInfo':info}}})
                send({'method':'turn/completed','params':{'turn':{'status':'completed'}}})
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = CodexAppServer(executableURL: executable)
        for (prompt, backup, shouldSwitch) in [
            ("check", true, true), ("check", false, false), ("started", true, false),
            ("limited", true, true), ("limited", false, false), ("limited started", true, false)
        ] {
            let stream = await server.send(streamId: UUID(), prompt: prompt, cwd: directory.path, threadId: nil,
                                           model: nil, permissionMode: .default, planMode: false,
                                           hasFallbackModel: backup, permissionServer: PermissionServer())
            var result: ResultEvent?
            var failure: String?
            for await event in stream {
                if case .result(let value) = event { result = value }
                if case .user(let message) = event, message.isError { failure = message.content }
            }
            XCTAssertEqual(result?.isError, shouldSwitch)
            XCTAssertEqual(AgentFallback.isUnavailable(failure ?? ""), shouldSwitch)
        }
    }
}

extension AgentFallbackDispatchTests {
    func testOlderPhonePreservesFallbacksAndNewPhoneCanClearThem() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = AgentHubStore(rootURL: folder)
        state.agentHubStoreInstance = store
        state.agentHubLoaded = true
        var profile = AgentProfile(name: "Assistant")
        state.agentProfiles = [profile]
        let backup = AgentModel(provider: .codex, id: "backup", displayName: "Backup")
        profile.fallbackModels = [backup]
        _ = try await state.performPhoneAgentRequest(.init(operation: .updateAgent, agent: profile))
        profile.name = "Edited"
        profile.fallbackModels = nil
        _ = try await state.performPhoneAgentRequest(.init(operation: .updateAgent, agent: profile))
        XCTAssertEqual(state.agentProfile(id: profile.id)?.fallbackModels, [backup])
        profile.fallbackModels = []
        _ = try await state.performPhoneAgentRequest(.init(operation: .updateAgent, agent: profile))
        await state.flushAgentHub()
        let saved = await store.load()
        XCTAssertEqual(saved.agents.first?.fallbackModels, [])
    }

    func testHelperExhaustsListAndSurfacesLastErrorOnce() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        var agent = AgentProfile(name: "Assistant")
        agent.workingDirectory = FileManager.default.temporaryDirectory.path
        agent.fallbackModels = [AgentModel(provider: .codex, id: "backup", displayName: "Second")]
        state.agentProfiles = [agent]
        let backend = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = backend
        let id = UUID().uuidString
        for message in ["server_overloaded", "Model unavailable"] {
            await backend.enqueueScript([.systemInit(sessionId: id),
                .init(delay: 0, event: .user(.init(toolUseId: nil, content: message, isError: true))),
                .result(sessionId: id, isError: true)], forCwd: FileManager.default.temporaryDirectory.path)
        }
        let result = try await state.sendCrossProject(projectId: agent.subagentProjectId, threadId: nil,
            prompt: "Check", agentProvider: .codex, model: "primary", timeoutSeconds: 8, includeIDEMCP: false)
        XCTAssertEqual(result.error, "Model unavailable")
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.model), ["primary", "backup"])
        XCTAssertEqual(state.stateForSession(id).messages.filter(\.isError).map(\.content), ["Model unavailable"])
    }
}
