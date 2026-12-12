import RxCodeCore
import XCTest
@testable import RxCode

/// Covers the thinking-level vocabulary now that it comes from the provider
/// rather than one hardcoded list.
///
@MainActor
final class ReasoningLevelTests: XCTestCase {

    private var appState: AppState!
    private var window: WindowState!
    private var defaultsSnapshot: [String: Any?] = [:]

    override func setUp() async throws {
        defaultsSnapshot = [
            "selectedAgentProvider": UserDefaults.standard.object(forKey: "selectedAgentProvider"),
        ]
        UserDefaults.standard.set("claudeCode", forKey: "selectedAgentProvider")
        appState = AppState(startBackgroundServices: false)
        appState.selectedAgentProvider = .claudeCode
        appState.agentBackendOverrides[.codex] = MockAgentBackend(provider: .codex)
        appState.agentBackendOverrides[.claudeCode] = MockAgentBackend(provider: .claudeCode)
        window = WindowState()
    }

    override func tearDown() async throws {
        window = nil
        appState = nil
        for (key, value) in defaultsSnapshot {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    // MARK: - Vocabularies

    func testClientReportedLevels() throws {
        let help = "--effort <level>  Effort level\n    (low, future)\n  --other <value>"
        XCTAssertEqual(ClaudeService.reasoningLevels(fromHelp: help).map(\.id), ["low", "future"])
        let json = #"{"models":[{"slug":"model","supported_reasoning_levels":[{"effort":"new","description":"Client description"}]}]}"#
        let catalog = try XCTUnwrap(CodexAppServer.decodeJSONValue(json))
        XCTAssertEqual(CodexAppServer.reasoningLevels(fromCatalog: catalog).first?.1,
                       [ReasoningLevel(id: "new", displayName: "New", levelDescription: "Client description")])
    }

    func testFastModeUsesAdvertisedTiersAndDoesNotChangeTheCodexThread() throws {
        let json = """
        {"models":[
          {"slug":"standard","service_tiers":[]},
          {"slug":"supported","service_tiers":[{"id":"priority"}]},
          {"slug":"fast","service_tiers":[{"id":"priority"}],"default_service_tier":"priority"},
          {"slug":"legacy","additional_speed_tiers":["fast"]}
        ]}
        """
        let catalog = try XCTUnwrap(CodexAppServer.decodeJSONValue(json))
        XCTAssertEqual(CodexAppServer.fastModeDefaults(fromCatalog: catalog),
                       ["supported": false, "fast": true, "legacy": false])
        for fast in [nil, true, false] as [Bool?] {
            let params = appState.codex.turnParams(threadId: "test", prompt: "hello", cwd: "/",
                                                   model: "supported", permissionMode: .default,
                                                   planMode: false, fastMode: fast)
            XCTAssertEqual(params["serviceTierForTurn"]?.stringValue, fast.map { $0 ? "priority" : "default" })
            XCTAssertNil(params["serviceTier"])
        }
    }

    func testClaudeFastModePreservesHookSettings() throws {
        let reply = #"{"type":"control_response","response":{"request_id":"rxcode-models","response":{"models":[{"value":"a","supportsFastMode":true},{"value":"b"}]}}}"#
        let catalog = try XCTUnwrap(ClaudeCodeServer.ModelCatalog(line: reply))
        XCTAssertEqual(catalog.fastModeDefaults, ["a": false])
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let hooks = Data(#"{"hooks":{"PreToolUse":[]}}"#.utf8)
        try hooks.write(to: original)
        defer { try? FileManager.default.removeItem(at: original) }
        let url = try ClaudeCodeServer.settingsForTurn(fastMode: true, hookSettingsPath: original.path)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        XCTAssertEqual(result["fastMode"], .bool(true))
        XCTAssertEqual(result["hooks"]?["PreToolUse"], .array([]))
        XCTAssertEqual(try Data(contentsOf: original), hooks)
    }

    func testCodexEffortIsValidatedForTheSelectedModel() async {
        appState.codexLevelsByModel = ["first": .levels(["high", "ultra"]), "second": .levels(["high"])]
        let accepted = await appState.sanitizedEffort("ultra", for: .codex, model: "first")
        let rejected = await appState.sanitizedEffort("ultra", for: .codex, model: "second")
        XCTAssertEqual(accepted, "ultra")
        XCTAssertNil(rejected)
    }

    func testCodexModelDoesNotInheritAnotherModelsLevels() async {
        await appState.loadReasoningLevels(for: .codex)
        appState.codexLevelsByModel = ["first": .levels(["high", "ultra"]), "second": []]
        XCTAssertFalse(appState.reasoningLevels(for: .codex).isEmpty)
        XCTAssertTrue(appState.reasoningLevels(for: .codex, model: "second").isEmpty)
        XCTAssertTrue(appState.reasoningLevels(for: .codex, model: "unknown").isEmpty)
        let unsupported = await appState.sanitizedEffort("high", for: .codex, model: "unknown")
        XCTAssertNil(unsupported)
    }

    func testClaudeLevelsRespectBothTheAgentAndModel() async throws {
        let reply = #"{"type":"control_response","response":{"request_id":"rxcode-models","response":{"models":[{"value":"a","supportedEffortLevels":["low","high","unknown"]},{"value":"b","supportsEffort":false},{"value":"c","supportedEffortLevels":[]},{"value":"legacy"}]}}}"#
        let catalog = try XCTUnwrap(ClaudeCodeServer.ModelCatalog(line: reply))
        appState.claudeModels = catalog.models
        appState.claudeEffortsByModel = catalog.efforts
        await appState.loadReasoningLevels(for: .claudeCode)
        XCTAssertEqual(appState.reasoningLevels(for: .claudeCode, model: "a").map(\.id), ["low", "high"])
        XCTAssertTrue(appState.reasoningLevels(for: .claudeCode, model: "b").isEmpty)
        XCTAssertTrue(appState.reasoningLevels(for: .claudeCode, model: "c").isEmpty)
        XCTAssertTrue(appState.reasoningLevels(for: .claudeCode, model: "unknown").isEmpty)
        XCTAssertEqual(appState.reasoningLevels(for: .claudeCode, model: "legacy"),
                       appState.reasoningLevels(for: .claudeCode))
        let unsupported = await appState.sanitizedEffort("max", for: .claudeCode, model: "a")
        XCTAssertNil(unsupported)
    }

    func testACPLevelsAreEmptyWithoutASelectedModel() {
        XCTAssertTrue(appState.reasoningLevels(for: .acp).isEmpty)
    }

    func testACPThinkingLevelsStayWithTheirClientAndModel() {
        let launch = ACPClientSpec.LaunchKind.binary(path: "/usr/bin/true", args: [], env: [:])
        appState.acpClients = [
            ACPClientSpec(id: "one", displayName: "One", launch: launch),
            ACPClientSpec(id: "two", displayName: "Two", launch: launch)
        ]
        appState.recordACPThinkingLevels(.levels(["deep"]), clientId: "one", model: "shared")
        appState.recordACPThinkingLevels(.levels(["quick"]), clientId: "two", model: "shared")
        appState.recordACPThinkingLevels(.levels(["minimal"]), clientId: "one", model: "other")

        XCTAssertEqual(appState.reasoningLevels(for: .acp, model: "one::shared").map(\.id), ["deep"])
        XCTAssertEqual(appState.reasoningLevels(for: .acp, model: "two::shared").map(\.id), ["quick"])
        XCTAssertEqual(appState.reasoningLevels(for: .acp, model: "one::other").map(\.id), ["minimal"])
        XCTAssertTrue(appState.reasoningLevels(for: .acp, model: "two::other").isEmpty)
    }

    func testACPThinkingLevelsPersistWithClientSpecAndSurviveReload() async throws {
        let persistence = MockAppStatePersistence()
        let firstLaunch = AppState(persistence: persistence, startBackgroundServices: false)
        let launch = ACPClientSpec.LaunchKind.binary(path: "/usr/local/bin/agy", args: ["acp"], env: [:])
        let antigravity = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: launch,
            models: ["gemini-2.5-pro", "gemini-2.5-flash"]
        )
        firstLaunch.acpClients = [antigravity]
        firstLaunch.recordACPThinkingLevels(.levels(["low", "high"]), clientId: "antigravity", model: "gemini-2.5-pro")
        firstLaunch.recordACPThinkingLevels(.levels(["low"]), clientId: "antigravity", model: "gemini-2.5-flash")
        await firstLaunch.acpClientsSaveTask?.value

        // Toggling enabled preserves stored thinking levels; changing launch clears them.
        var toggled = try XCTUnwrap(firstLaunch.acpClients.first)
        toggled.enabled = false
        firstLaunch.updateACPClient(toggled)
        XCTAssertEqual(firstLaunch.acpClients.first?.thinkingLevelsByModel?["gemini-2.5-pro"]?.map(\.id), ["low", "high"])
        toggled.enabled = true
        firstLaunch.updateACPClient(toggled)
        await firstLaunch.acpClientsSaveTask?.value

        let reopened = AppState(persistence: persistence, startBackgroundServices: false)
        await reopened.loadACPClientsFromDisk()
        XCTAssertTrue(reopened.hasLoadedReasoningLevels(for: .acp, model: "antigravity::gemini-2.5-pro"))
        XCTAssertEqual(reopened.reasoningLevels(for: .acp, model: "antigravity::gemini-2.5-pro").map(\.id), ["low", "high"])
        XCTAssertEqual(reopened.reasoningLevels(for: .acp, model: "antigravity::gemini-2.5-flash").map(\.id), ["low"])

        let snapshot = reopened.mobileSettingsSnapshot()
        XCTAssertEqual(
            snapshot.reasoningLevelsByModel?[AgentModel.key(for: "antigravity::gemini-2.5-pro", provider: .acp)]?.map(\.id),
            ["low", "high"]
        )
    }

    /// The Settings default is picked before any provider is known, so it is
    /// the only place the union belongs — and it must actually be the union.
    func testGlobalDefaultListIsTheUnionWithoutDuplicates() async {
        await appState.loadReasoningLevels(for: .codex)
        await appState.loadReasoningLevels(for: .claudeCode)
        let union = appState.availableEfforts
        XCTAssertEqual(union, ["minimal", "low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(Set(union).count, union.count, "No duplicates across the two vocabularies")
    }

    // MARK: - Cache

    func testLoadReasoningLevelsPopulatesThenServesFromCache() async {
        XCTAssertTrue(appState.reasoningLevels(for: .codex).isEmpty, "Empty before loading")

        await appState.loadReasoningLevels(for: .codex)

        XCTAssertEqual(appState.reasoningLevels(for: .codex).map(\.id), ["minimal", "low", "medium", "high"])
        XCTAssertTrue(
            appState.reasoningLevels(for: .claudeCode).isEmpty,
            "Loading one provider must not populate another"
        )
    }

    // MARK: - Reconciling a stale selection

    /// Switching Claude → Codex used to leave `max` selected and showing, even
    /// though Codex rejects it.
    func testEffortNotAcceptedByTheNewProviderFallsBackToAuto() async {
        await appState.loadReasoningLevels(for: .codex)
        appState.setSessionEffort("max", in: window)

        appState.reconcileSessionEffort(in: window, provider: .codex)

        XCTAssertNil(window.sessionEffort)
    }

    func testAnEffortTheProviderAcceptsIsKept() async {
        await appState.loadReasoningLevels(for: .codex)
        appState.setSessionEffort("high", in: window)

        appState.reconcileSessionEffort(in: window, provider: .codex)

        XCTAssertEqual(window.sessionEffort, "high")
    }

    /// An unloaded provider reports an empty list, which means "don't know yet"
    /// — not "accepts nothing". Discarding the user's pick on that would lose
    /// it every launch.
    func testSelectionSurvivesWhileLevelsAreStillLoading() {
        appState.setSessionEffort("xhigh", in: window)

        appState.reconcileSessionEffort(in: window, provider: .codex)

        XCTAssertEqual(window.sessionEffort, "xhigh")
    }

    // MARK: - Codex wire format

    func testCodexEffortBecomesAConfigOverride() {
        XCTAssertEqual(
            CodexAppServer.effortOverrides("high"),
            ["-c", "model_reasoning_effort=\"high\""]
        )
    }

    /// "Auto" means "leave whatever ~/.codex/config.toml says".
    func testCodexEmitsNoOverrideForAuto() {
        XCTAssertTrue(CodexAppServer.effortOverrides(nil).isEmpty)
    }

    func testCodexForwardsNewlyReportedLevel() {
        XCTAssertEqual(CodexAppServer.effortOverrides("ultra"), ["-c", "model_reasoning_effort=\"ultra\""])
    }
}
