import Foundation
import XCTest
import RxAgentClients
import RxCodeCore
@testable import RxCode

@MainActor
final class AntigravitySupportTests: XCTestCase {

    func testAntigravityUpdateSkipsAnInstalledCurrentOrNewerRelease() {
        XCTAssertTrue(AppState.isAntigravityCLIUpToDate(installed: "1.5.29", latest: "1.5.29"))
        XCTAssertTrue(AppState.isAntigravityCLIUpToDate(installed: "1.6.0", latest: "1.5.29"))
        XCTAssertFalse(AppState.isAntigravityCLIUpToDate(installed: "1.5.28", latest: "1.5.29"))
        XCTAssertFalse(AppState.isAntigravityCLIUpToDate(installed: nil, latest: "1.5.29"))
        XCTAssertFalse(AppState.isAntigravityCLIUpToDate(installed: "1.5.29", latest: "unknown"))
        XCTAssertFalse(AppState.isAntigravityCLIUpToDate(installed: "1.5.29-beta.1", latest: "1.5.29"))
    }

    func testUninstallRemovesOnlyAntigravityExecutable() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("agy")
        let neighboringFile = directory.appendingPathComponent("other-cli")
        try Data("agy".utf8).write(to: executable)
        try Data("other".utf8).write(to: neighboringFile)

        try AppState.removeAntigravityExecutable(at: executable.path)
        try AppState.removeAntigravityExecutable(at: executable.path)
        XCTAssertFalse(files.fileExists(atPath: executable.path))
        XCTAssertTrue(files.fileExists(atPath: neighboringFile.path))

        try files.createSymbolicLink(at: executable, withDestinationURL: neighboringFile)
        XCTAssertThrowsError(try AppState.removeAntigravityExecutable(at: executable.path))
        XCTAssertTrue(files.fileExists(atPath: executable.path))
        XCTAssertTrue(files.fileExists(atPath: neighboringFile.path))

        try files.removeItem(at: executable)
        try files.createDirectory(at: executable, withIntermediateDirectories: false)
        XCTAssertThrowsError(try AppState.removeAntigravityExecutable(at: executable.path))
        XCTAssertTrue(files.fileExists(atPath: executable.path))
    }

    // MARK: - Client Capabilities & File Read Policy

    func testAntigravityClientDetectionAndInitializeCapabilities() {
        let official = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .binary(path: "/Users/test/.local/bin/agy", args: ["acp"], env: [:])
        )
        let catalog = ACPClientSpec(
            id: "antigravity-acp",
            registryId: "antigravity-acp",
            displayName: "Antigravity ACP",
            launch: .binary(path: "/Users/test/Library/Application Support/RxCode/acp/antigravity-acp/agy_acp_server.par", args: [], env: [:])
        )
        let generic = ACPClientSpec(
            id: "opencode",
            registryId: "opencode",
            displayName: "OpenCode",
            launch: .binary(path: "/usr/local/bin/opencode", args: ["acp"], env: [:])
        )

        XCTAssertTrue(ACPService.isAntigravityClient(official))
        XCTAssertFalse(ACPService.isAntigravityClient(catalog))
        XCTAssertFalse(ACPService.isAntigravityClient(generic))

        XCTAssertTrue(AppState.isAntigravityClient(official))
        XCTAssertFalse(AppState.isLegacyCatalogAntigravityClient(official))
        XCTAssertFalse(AppState.isAntigravityClient(catalog))
        XCTAssertTrue(AppState.isLegacyCatalogAntigravityClient(catalog))

        let params = ACPService.initializeParams(for: official)
        let caps = params["clientCapabilities"]?.objectValue
        let fs = caps?["fs"]?.objectValue
        XCTAssertEqual(fs?["readTextFile"]?.boolValue, false, "\(official.id) should keep native reads")
        XCTAssertEqual(fs?["writeTextFile"]?.boolValue, true, "\(official.id) should preserve writeTextFile")
        XCTAssertEqual(caps?["terminal"]?.boolValue, false)

        let genericFS = ACPService.initializeParams(for: generic)["clientCapabilities"]?.objectValue?["fs"]?.objectValue
        XCTAssertEqual(genericFS?["readTextFile"]?.boolValue, true)
    }

    // MARK: - Permission Modes & Capabilities

    func testOfficialAntigravityModeSelectorHidesUnsupportedBypassAndExposesNativeAuto() throws {
        let result = try decode("""
        {"sessionId":"s-official","modes":{"currentModeId":"default","availableModes":[
          {"id":"default","name":"Default"},
          {"id":"accept-edits","name":"Accept Edits"},
          {"id":"auto","name":"Auto"},
          {"id":"plan","name":"Plan"}
        ]}}
        """)
        let selector = try XCTUnwrap(ACPService.parseModeSelector(from: result))
        XCTAssertEqual(selector.baselineModeId, "default")
        XCTAssertEqual(selector.acceptEditsModeId, "accept-edits")
        XCTAssertEqual(selector.autoModeId, "auto")
        XCTAssertEqual(selector.planModeId, "plan")
        XCTAssertNil(selector.bypassModeId)
        XCTAssertEqual(selector.supportedPermissionModes, [.default, .acceptEdits, .auto])
        XCTAssertFalse(selector.supportedPermissionModes.contains(.bypassPermissions))
        XCTAssertEqual(selector.permissionMode(forModeId: "auto"), .auto)
        XCTAssertEqual(selector.permissionMode(forModeId: "accept-edits"), .acceptEdits)
        XCTAssertEqual(selector.permissionMode(forModeId: "plan"), .plan)
        XCTAssertEqual(selector.permissionMode(forModeId: "default"), .default)
        XCTAssertEqual(ACPService.targetModeId(for: .auto, selector: selector), "auto")
        XCTAssertEqual(ACPService.targetModeId(for: .acceptEdits, selector: selector), "accept-edits")
        XCTAssertEqual(ACPService.targetModeId(for: .plan, selector: selector), "plan")
    }

    func testCatalogAntigravityModeSelectorUsesBaselineForRxCodeAutoReviewAndSupportsBypass() throws {
        let result = try decode("""
        {"sessionId":"s-catalog","modes":{"currentModeId":"default","availableModes":[
          {"id":"default","name":"Default"},
          {"id":"auto_edit","name":"Auto Edit"},
          {"id":"yolo","name":"YOLO"}
        ]}}
        """)
        let selector = try XCTUnwrap(ACPService.parseModeSelector(from: result))
        XCTAssertEqual(selector.baselineModeId, "default")
        XCTAssertEqual(selector.acceptEditsModeId, "auto_edit")
        XCTAssertNil(selector.autoModeId)
        XCTAssertNil(selector.planModeId)
        XCTAssertEqual(selector.bypassModeId, "yolo")
        XCTAssertEqual(selector.supportedPermissionModes, [.default, .acceptEdits, .auto, .bypassPermissions])
        XCTAssertEqual(ACPService.targetModeId(for: .auto, selector: selector), "default")
        XCTAssertEqual(ACPService.targetModeId(for: .acceptEdits, selector: selector), "auto_edit")
        XCTAssertEqual(ACPService.targetModeId(for: .bypassPermissions, selector: selector), "yolo")
    }

    func testSessionCapabilityDetectionSupportsObjectAndBooleanForms() throws {
        let objectResume = try decode("""
        {"agentCapabilities":{"loadSession":false,"sessionCapabilities":{"resume":{},"list":{}}}}
        """)
        XCTAssertTrue(ACPService.agentSupportsResumeSession(objectResume))
        XCTAssertFalse(ACPService.agentSupportsLoadSession(objectResume))

        let boolLoad = try decode("""
        {"agentCapabilities":{"loadSession":true}}
        """)
        XCTAssertFalse(ACPService.agentSupportsResumeSession(boolLoad))
        XCTAssertTrue(ACPService.agentSupportsLoadSession(boolLoad))

        let nestedLoad = try decode("""
        {"agentCapabilities":{"sessionCapabilities":{"load":{}}}}
        """)
        XCTAssertTrue(ACPService.agentSupportsLoadSession(nestedLoad))

        let none = try decode("""
        {"agentCapabilities":{"loadSession":false,"sessionCapabilities":{}}}
        """)
        XCTAssertFalse(ACPService.agentSupportsResumeSession(none))
        XCTAssertFalse(ACPService.agentSupportsLoadSession(none))
    }

    // MARK: - CLI Usage Conversion

    func testAntigravityCLIMetricsSortWindowsAndFeedQuotaWindows() {
        let resetDate = Date(timeIntervalSince1970: 1_900_000_000)
        let cliSnapshot = AntigravityUsageSnapshot(
            groups: [
                AntigravityUsageGroup(
                    label: "Gemini 2.5 Pro",
                    models: ["gemini-2.5-pro"],
                    buckets: [
                        AntigravityUsageBucket(window: "weekly", remainingFraction: 0.75, resetTime: nil, resetAt: resetDate),
                        AntigravityUsageBucket(window: "5h", remainingFraction: 0.60, resetTime: nil, resetAt: resetDate)
                    ]
                )
            ],
            fetchedAt: resetDate
        )

        let metrics = ACPUsageService.antigravityCLIMetrics(from: cliSnapshot)
        XCTAssertEqual(metrics.count, 2)
        XCTAssertEqual(metrics[0].id, "0:5h")
        XCTAssertEqual(metrics[0].title, "Gemini 2.5 Pro · 5-hour")
        XCTAssertEqual(metrics[0].value ?? -1, 40.0, accuracy: 0.01)
        XCTAssertEqual(metrics[1].id, "0:weekly")
        XCTAssertEqual(metrics[1].title, "Gemini 2.5 Pro · Weekly")
        XCTAssertEqual(metrics[1].value ?? -1, 25.0, accuracy: 0.01)

        let snapshot = UsagePluginSnapshot(
            id: UUID(),
            pluginID: ACPUsageProvider.antigravity.pluginID,
            title: "Google Antigravity usage",
            scope: ACPUsageProvider.antigravity.title,
            period: "Current account limits",
            fetchedAt: resetDate,
            metrics: metrics
        )
        let windows = snapshot.acpQuotaWindows()
        XCTAssertEqual(windows?.groupTitle, "Gemini 2.5 Pro")
        XCTAssertEqual(windows?.fiveHour?.id, "0:5h")
        XCTAssertEqual(windows?.weekly?.id, "0:weekly")
    }

    // MARK: - Consolidation & Mobile Snapshot Isolation

    func testAntigravityConsolidationPrefersOfficialAndExcludesSetupSentinelFromMobile() {
        let appState = AppState()
        let official = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .binary(path: "/Users/test/.local/bin/agy", args: ["acp"], env: [:]),
            models: ["gemini-2.5-pro"]
        )
        let catalog = ACPClientSpec(
            id: "antigravity-acp",
            registryId: "antigravity-acp",
            displayName: "Antigravity ACP",
            launch: .binary(path: "/Users/test/acp/agy_acp_server.par", args: [], env: [:]),
            models: ["gemini-2.5-flash"]
        )
        appState.acpClients = [catalog, official]
        appState.selectedAgentProvider = .acp
        appState.selectedACPClientId = "antigravity-acp"
        appState.selectedModel = "antigravity-acp::gemini-2.5-pro"
        appState.pruneLegacyAntigravityCatalogClients()
        XCTAssertTrue(appState.acpClients.isEmpty)
        XCTAssertEqual(appState.selectedAgentProvider, .antigravity)
        XCTAssertEqual(appState.selectedModel, "gemini-2.5-pro")

        appState.antigravityInstallation = AntigravityInstallation(
            kind: .officialCLI,
            executablePath: "/Users/test/.local/bin/agy",
            arguments: ["acp"],
            version: "1.5.29",
            source: .localBin
        )
        appState.antigravityAccountStatus = AntigravityAccountStatus(
            state: .googleOAuth,
            accountEmail: "user@example.com"
        )
        appState.antigravityModels = [
            AgentModel(provider: .antigravity, id: "gemini-4-neon", displayName: "Gemini 4 Neon", description: "Google Antigravity")
        ]

        let desktopSections = appState.availableAgentModelSections(includeFlowcy: false, includeAntigravitySetup: true)
        let antigravitySections = desktopSections.filter { $0.provider == .antigravity }
        XCTAssertEqual(antigravitySections.count, 1)
        XCTAssertEqual(antigravitySections.first?.id, "antigravity")

        // When not installed, desktop can show the setup sentinel, but mobile snapshots must exclude it.
        appState.antigravityInstallation = nil
        appState.antigravityModels = []
        appState.antigravityAccountStatus = AntigravityAccountStatus(state: .signedOut)
        let setupDesktopSections = appState.availableAgentModelSections(includeFlowcy: false, includeAntigravitySetup: true)
        XCTAssertTrue(setupDesktopSections.contains(where: {
            $0.id == "antigravity:setup" && $0.models.contains(where: { $0.id == AppState.antigravitySetupSentinelID })
        }))

        let mobileSections = appState.availableAgentModelSections(includeFlowcy: true, includeAntigravitySetup: false)
        XCTAssertFalse(mobileSections.contains(where: {
            $0.id == "antigravity:setup" || $0.models.contains(where: { $0.id == AppState.antigravitySetupSentinelID })
        }))

        // Usage reconciliation creates a single Antigravity usage integration for the official CLI.
        appState.antigravityInstallation = AntigravityInstallation(
            kind: .officialCLI,
            executablePath: "/Users/test/.local/bin/agy",
            arguments: [],
            version: "1.5.29",
            source: .localBin
        )
        appState.usageDashboard = UsageDashboard()
        appState.reconcileACPUsageIntegrations()
        let antigravityUsageIntegrations = appState.usageDashboard.integrations.filter {
            $0.pluginID == ACPUsageProvider.antigravity.pluginID
        }
        XCTAssertEqual(antigravityUsageIntegrations.count, 1)
        XCTAssertEqual(antigravityUsageIntegrations.first?.resource, "antigravity")
        XCTAssertNotNil(appState.acpUsageIntegration(for: "antigravity", provider: .antigravity))
    }

    // MARK: - Protocol: Verified Resume, Replay-Suppressed Load, Restore Failure, Fail-Closed Mode

    func testVerifiedSessionResumePreservesSessionIdWhenAgentOmitsIt() async throws {
        let (service, spec, cwd) = try makeMockAntigravityFixture(behavior: "resume_omit_id")
        let stream = await service.send(BackendSendRequest(
            streamId: UUID(),
            prompt: "what is my token?",
            cwd: cwd.path,
            sessionId: "persisted-sess-1",
            model: nil,
            effort: nil,
            permissionMode: .default,
            acpSpec: spec,
            clientSessionKey: "persisted-sess-1"
        ))

        var chunks: [String] = []
        var result: ResultEvent?
        var restoreFailure: ACPRestoreFailureEvent?
        var thinkingDiscoveredCount = 0
        for await event in stream {
            switch event {
            case .unknown(let frame): chunks.append(frame)
            case .result(let r): result = r
            case .acpRestoreFailed(let f): restoreFailure = f
            case .acpThinkingLevelsDiscovered: thinkingDiscoveredCount += 1
            default: break
            }
        }

        XCTAssertNil(restoreFailure)
        XCTAssertEqual(result?.isError, false)
        XCTAssertEqual(result?.sessionId, "persisted-sess-1")
        XCTAssertEqual(thinkingDiscoveredCount, 0, "Resuming a session without configOptions must not overwrite cached thinking levels")
        XCTAssertTrue(chunks.contains(where: { $0.contains("RESUMED:persisted-sess-1") }))
    }

    func testReplaySuppressedSessionLoadDiscardsHistoricalReplayUpdates() async throws {
        let (service, spec, cwd) = try makeMockAntigravityFixture(behavior: "load_with_replay")
        let stream = await service.send(BackendSendRequest(
            streamId: UUID(),
            prompt: "live follow up",
            cwd: cwd.path,
            sessionId: "loaded-sess-1",
            model: nil,
            effort: nil,
            permissionMode: .default,
            acpSpec: spec,
            clientSessionKey: "loaded-sess-1"
        ))

        var chunks: [String] = []
        var result: ResultEvent?
        for await event in stream {
            switch event {
            case .unknown(let frame): chunks.append(frame)
            case .result(let r): result = r
            default: break
            }
        }

        XCTAssertEqual(result?.isError, false)
        XCTAssertEqual(result?.sessionId, "loaded-sess-1")
        XCTAssertFalse(chunks.contains(where: { $0.contains("HISTORICAL_REPLAY_CHUNK") }),
                       "Historical replay during session/load must be suppressed")
        XCTAssertTrue(chunks.contains(where: { $0.contains("LIVE_REPLY:loaded-sess-1") }))
    }

    func testRestoreFailureEmitsExplicitEventWithoutSilentNewSession() async throws {
        let (service, spec, cwd) = try makeMockAntigravityFixture(behavior: "restore_fails")
        let stream = await service.send(BackendSendRequest(
            streamId: UUID(),
            prompt: "continue old thread",
            cwd: cwd.path,
            sessionId: "dead-sess-1",
            model: nil,
            effort: nil,
            permissionMode: .default,
            acpSpec: spec,
            clientSessionKey: "dead-sess-1"
        ))

        var restoreFailure: ACPRestoreFailureEvent?
        var chunks: [String] = []
        for await event in stream {
            switch event {
            case .acpRestoreFailed(let f): restoreFailure = f
            case .unknown(let frame): chunks.append(frame)
            default: break
            }
        }

        XCTAssertEqual(restoreFailure?.sessionId, "dead-sess-1")
        XCTAssertFalse(chunks.contains(where: { $0.contains("SILENT_NEW_SESSION") }),
                       "Must not silently fall back to session/new when restore fails")
    }

    func testManualModeSwitchFailureRevertsAndFailsClosedBeforePrompt() async throws {
        let (service, spec, cwd) = try makeMockAntigravityFixture(behavior: "fail_switch_to_manual")
        let sessionKey = "fail-closed-thread"

        // Turn 1 starts in Auto (confirmed).
        let turn1 = await service.send(BackendSendRequest(
            streamId: UUID(),
            prompt: "turn 1 in auto",
            cwd: cwd.path,
            sessionId: nil,
            model: nil,
            effort: nil,
            permissionMode: .auto,
            acpSpec: spec,
            clientSessionKey: sessionKey
        ))
        var sessionId: String?
        var turn1Result: ResultEvent?
        for await event in turn1 {
            if case .result(let r) = event {
                turn1Result = r
                sessionId = r.sessionId
            }
        }
        XCTAssertEqual(turn1Result?.isError, false)
        let resolvedSessionId = try XCTUnwrap(sessionId)

        // Turn 2 requests Manual (.default), but mock agent rejects session/set_mode("default").
        // RxCode must fail closed BEFORE sending session/prompt.
        let turn2 = await service.send(BackendSendRequest(
            streamId: UUID(),
            prompt: "dangerous edit in manual",
            cwd: cwd.path,
            sessionId: resolvedSessionId,
            model: nil,
            effort: nil,
            permissionMode: .default,
            acpSpec: spec,
            clientSessionKey: sessionKey
        ))
        var modeEvents: [ACPModeStateEvent] = []
        var chunks: [String] = []
        var turn2Result: ResultEvent?
        for await event in turn2 {
            switch event {
            case .acpModeStateChanged(let m): modeEvents.append(m)
            case .unknown(let frame): chunks.append(frame)
            case .result(let r): turn2Result = r
            default: break
            }
        }

        XCTAssertEqual(turn2Result?.isError, true)
        XCTAssertTrue(modeEvents.contains(where: { $0.modeSwitchFailed && $0.confirmedMode == .auto }))
        XCTAssertFalse(chunks.contains(where: { $0.contains("PROMPT_EXECUTED_IN_AUTO") }),
                       "Prompt must not be sent when Manual mode could not be confirmed")
    }

    func testAntigravityAutoPermitsIDEToolsAndPromptsForExternalMCPTools() async throws {
        let (service, spec, cwd) = try makeMockAntigravityFixture(behavior: "ide_mcp_permissions")
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let promptedTools = Task { () -> [String] in
            var tools: [String] = []
            for await request in subscription.stream {
                tools.append(request.toolName)
                await permissions.respond(toolUseId: request.id, decision: .deny)
            }
            return tools
        }

        let ideBridge: JSONValue = .object([
            "name": .string("rxcode-ide"),
            "command": .string("/usr/bin/true"),
            "args": .array([]),
            "env": .array([]),
        ])
        let stream = await service.send(BackendSendRequest(
            streamId: UUID(),
            prompt: "update todos",
            cwd: cwd.path,
            sessionId: nil,
            model: nil,
            effort: nil,
            permissionMode: .default,
            acpMCPServers: [ideBridge],
            acpSpec: spec,
            clientSessionKey: "antigravity-ide-mcp-permissions"
        ))

        var chunks: [String] = []
        var result: ResultEvent?
        for await event in stream {
            switch event {
            case .unknown(let frame): chunks.append(frame)
            case .result(let r): result = r
            default: break
            }
        }
        await permissions.unsubscribe(token: subscription.token)
        let prompted = await promptedTools.value

        XCTAssertEqual(result?.isError, false)
        XCTAssertEqual(prompted, ["MCP Tool mcp_route_1234_external", "MCP Tool ide__set_todos"])
        XCTAssertTrue(chunks.contains(where: { $0.contains("DECISIONS:allow_once,reject_once,reject_once") }),
                      "Expected IDE tool auto-allowed and routed/external MCP tools rejected; got \(chunks)")
    }

    // MARK: - Helpers

    private func decode(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    private func makeMockAntigravityFixture(behavior: String) throws -> (ACPService, ACPClientSpec, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("antigravity-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("mock_agy.py")
        let script = """
        #!/usr/bin/env python3
        import json, sys, os

        behavior = os.environ.get("MOCK_BEHAVIOR", "")
        current_mode = "default"
        session_id = "new-sess-1"

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            rid = msg.get("id")
            params = msg.get("params") or {}

            if method == "initialize":
                caps = {"loadSession": False, "sessionCapabilities": {}}
                if behavior in ("resume_omit_id", "restore_fails"):
                    caps = {"loadSession": False, "sessionCapabilities": {"resume": {}}}
                elif behavior == "load_with_replay":
                    caps = {"loadSession": True, "sessionCapabilities": {}}
                send({"jsonrpc": "2.0", "id": rid, "result": {
                    "protocolVersion": 1,
                    "agentCapabilities": caps
                }})
            elif method == "session/new":
                session_id = "new-sess-1"
                if behavior == "restore_fails":
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {
                        "sessionId": session_id,
                        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "SILENT_NEW_SESSION"}}
                    }})
                send({"jsonrpc": "2.0", "id": rid, "result": {
                    "sessionId": session_id,
                    "modes": {
                        "currentModeId": current_mode,
                        "availableModes": [
                            {"id": "default", "name": "Default"},
                            {"id": "accept-edits", "name": "Accept Edits"},
                            {"id": "auto", "name": "Auto"},
                            {"id": "plan", "name": "Plan"}
                        ]
                    }
                }})
            elif method == "session/resume":
                if behavior == "restore_fails":
                    send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32002, "message": "Session not found"}})
                else:
                    session_id = params.get("sessionId") or "resumed-fallback"
                    # Intentionally omit sessionId (matching catalog 1.5.2 behavior)
                    send({"jsonrpc": "2.0", "id": rid, "result": {
                        "modes": {
                            "currentModeId": current_mode,
                            "availableModes": [
                                {"id": "default", "name": "Default"},
                                {"id": "auto", "name": "Auto"}
                            ]
                        }
                    }})
            elif method == "session/load":
                session_id = params.get("sessionId") or "loaded-fallback"
                # Emit historical replay chunk during session/load
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": session_id,
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "HISTORICAL_REPLAY_CHUNK"}}
                }})
                send({"jsonrpc": "2.0", "id": rid, "result": {
                    "sessionId": session_id,
                    "modes": {
                        "currentModeId": current_mode,
                        "availableModes": [
                            {"id": "default", "name": "Default"},
                            {"id": "auto", "name": "Auto"}
                        ]
                    }
                }})
            elif method == "session/set_mode":
                requested = params.get("modeId")
                if behavior == "fail_switch_to_manual" and requested == "default":
                    send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "Mode switch rejected"}})
                else:
                    current_mode = requested
                    send({"jsonrpc": "2.0", "id": rid, "result": {}})
            elif method == "session/prompt":
                if behavior == "ide_mcp_permissions":
                    requests = [
                        ("perm-ide-1", "MCP Tool ide__set_todos", {
                            "ServerName": "rxcode-ide",
                            "ToolName": "ide__set_todos",
                            "Arguments": {"todos": [{"content": "Step 1", "status": "in_progress"}]}
                        }),
                        ("perm-route-2", "MCP Tool mcp_route_1234_external", {
                            "ServerName": "rxcode-ide",
                            "ToolName": "mcp_route_1234_external",
                            "Arguments": {}
                        }),
                        ("perm-ext-3", "MCP Tool ide__set_todos", {
                            "ServerName": "external-server",
                            "ToolName": "ide__set_todos",
                            "Arguments": {}
                        }),
                    ]
                    decisions = []
                    for req_id, title, raw_input in requests:
                        send({"jsonrpc": "2.0", "id": req_id, "method": "session/request_permission", "params": {
                            "sessionId": session_id,
                            "toolCall": {"toolCallId": req_id, "title": title, "rawInput": raw_input},
                            "options": [
                                {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                                {"optionId": "allow_always", "name": "Always Allow", "kind": "allow_always"},
                                {"optionId": "reject_once", "name": "Deny", "kind": "reject_once"},
                            ]
                        }})
                        reply = json.loads(sys.stdin.readline())
                        outcome = (reply.get("result") or {}).get("outcome") or {}
                        decisions.append(outcome.get("optionId") or outcome.get("outcome") or "none")
                    text = "DECISIONS:" + ",".join(decisions)
                elif behavior == "fail_switch_to_manual" and current_mode == "auto":
                    text = "PROMPT_EXECUTED_IN_AUTO"
                elif behavior == "resume_omit_id":
                    text = f"RESUMED:{session_id}"
                elif behavior == "load_with_replay":
                    text = f"LIVE_REPLY:{session_id}"
                else:
                    text = f"OK:{session_id}:{current_mode}"
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": session_id,
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}
                }})
                send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            elif rid is not None:
                send({"jsonrpc": "2.0", "id": rid, "result": {}})
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let spec = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .custom(
                command: "/usr/bin/python3",
                args: ["-u", scriptURL.path],
                env: ["MOCK_BEHAVIOR": behavior]
            )
        )
        let service = ACPService()
        return (service, spec, dir)
    }

    // MARK: - Top Menu & Footer Google Identity

    func testTopMenuSelectionIncludesGoogleAndResolvesAntigravityUsage() {
        let appState = AppState()
        let antigravity = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .binary(path: "/Users/test/.local/bin/agy", args: ["acp"], env: [:]),
            models: ["gemini-2.5-pro"]
        )
        let otherACP = ACPClientSpec(
            id: "opencode",
            registryId: "opencode",
            displayName: "OpenCode",
            launch: .binary(path: "/usr/local/bin/opencode", args: [], env: [:]),
            models: ["claude-sonnet"]
        )
        appState.acpClients = [antigravity, otherACP]

        XCTAssertEqual(MenuBarAgentSelection.pickerChoices, [.claudeCode, .codex, .google])
        XCTAssertEqual(MenuBarAgentSelection.google.pickerTitle, "Google")
        XCTAssertEqual(MenuBarAgentSelection.google.headerTitle, "Google Usage")
        XCTAssertEqual(MenuBarAgentSelection.google.shortLabel, "GOOGLE")

        appState.setDefaultGoogleAntigravity()
        XCTAssertEqual(appState.selectedAgentProvider, .antigravity)
        XCTAssertTrue(appState.isSelectedProviderGoogleAntigravity)
        XCTAssertEqual(MenuBarAgentSelection.current(in: appState), .google)

        XCTAssertTrue(appState.isAntigravitySelection(model: "antigravity::gemini-2.5-pro", clientID: nil))
        XCTAssertFalse(appState.isAntigravitySelection(model: "opencode::claude-sonnet", clientID: "opencode"))

        let integration = UsageIntegration(
            pluginID: ACPUsageProvider.antigravity.pluginID,
            title: "Google Antigravity usage",
            resource: "antigravity"
        )
        let snapshot = UsagePluginSnapshot(
            id: integration.id,
            pluginID: integration.pluginID,
            title: integration.title,
            scope: ACPUsageProvider.antigravity.title,
            period: "Current",
            metrics: [
                UsageMetric("0:gemini-2.5-pro:5h", "Gemini 2.5 Pro · 5-hour", value: 40, unit: "%"),
                UsageMetric("0:gemini-2.5-pro:weekly", "Gemini 2.5 Pro · Weekly", value: 41, unit: "%"),
            ]
        )
        appState.usageDashboard = UsageDashboard(integrations: [integration], snapshots: [snapshot])

        let windows = appState.googleAntigravityQuotaWindows()
        XCTAssertEqual(windows?.fiveHour?.value, 40)
        XCTAssertEqual(windows?.weekly?.value, 41)
    }
}
