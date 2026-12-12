import RxCodeCore
import XCTest
@testable import RxCode

/// Covers the guard that stops a thinking level reaching an agent that rejects
/// it.
///
/// Effort is chosen in places that don't know which agent will run: the global
/// Settings default spans every provider, and automated callers can supply an
/// explicit effort. A level one client accepts can fail in another client's
/// configuration.
///
/// Every send path funnels through `resolveStreamPreflight`, so these assert on
/// what actually reached the backend rather than on the helper alone.
@MainActor
final class EffortSanitizationTests: XCTestCase {

    private var appState: AppState!
    private var claudeBackend: MockAgentBackend!
    private var codexBackend: MockAgentBackend!
    private var window: WindowState!
    private var project: Project!
    private var defaultsSnapshot: [String: Any?] = [:]

    override func setUp() async throws {
        defaultsSnapshot = [
            "selectedAgentProvider": UserDefaults.standard.object(forKey: "selectedAgentProvider"),
            "selectedEffort": UserDefaults.standard.object(forKey: "selectedEffort"),
        ]
        UserDefaults.standard.set("claudeCode", forKey: "selectedAgentProvider")

        appState = AppState(startBackgroundServices: false)
        appState.selectedAgentProvider = .claudeCode

        claudeBackend = MockAgentBackend(provider: .claudeCode)
        codexBackend = MockAgentBackend(provider: .codex)
        appState.agentBackendOverrides[.claudeCode] = claudeBackend
        appState.agentBackendOverrides[.codex] = codexBackend

        project = Project(
            name: "effort",
            path: "/tmp/rxcode-effort-\(UUID().uuidString)",
            gitHubRepo: nil
        )
        appState.projects = [project]

        window = WindowState()
        window.selectedProject = project
    }

    override func tearDown() async throws {
        for key in appState.sessionStates.keys where appState.sessionStates[key]?.isStreaming == true {
            appState.sessionStates[key]?.streamTask?.cancel()
            appState.sessionStates[key]?.flushTask?.cancel()
        }
        window = nil
        claudeBackend = nil
        codexBackend = nil
        appState = nil
        for (key, value) in defaultsSnapshot {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// Runs one turn and returns the effort the backend was actually asked for.
    private func effortReachingBackend(
        _ backend: MockAgentBackend,
        provider: AgentProvider,
        effort: String?
    ) async throws -> String?? {
        _ = try await appState.sendCrossProject(
            projectId: project.id,
            threadId: nil,
            prompt: "go",
            agentProvider: provider,
            effort: effort,
            waitForResponse: true,
            timeoutSeconds: 10
        )
        let requests = await backend.receivedRequests
        return requests.last.map(\.effort)
    }

    func testFastModeReachesOnlyTheChosenModelWithoutChangingEffort() async throws {
        appState.fastModeDefaults[.codex] = ["first": false]
        appState.setSessionModel("first", provider: .codex, in: window)
        appState.setSessionEffort("high", in: window)
        appState.setFastMode(true, provider: .codex, model: "first", in: window)
        XCTAssertNil(appState.fastModeOverride(provider: .claudeCode, model: "first", in: window))
        XCTAssertNil(appState.fastModeOverride(provider: .codex, model: "second", in: window))
        await appState.sendPrompt("hello", includeIDEMCP: false, useProjectEffortForNewChat: true, in: window)
        await appState.streamState(in: window).streamTask?.value
        let requests = await codexBackend.receivedRequests
        XCTAssertEqual(requests.last?.fastMode, true)
        XCTAssertEqual(requests.last?.effort, "high")
        XCTAssertEqual(appState.fastModeOverride(provider: .codex, model: "first", in: window), true)
        appState.setFastMode(false, provider: .codex, model: "first", in: window)
        XCTAssertEqual(appState.fastModeOverride(provider: .codex, model: "first", in: window), false)
    }

    // MARK: - The union default leaking across providers

    /// `minimal` is Codex's. Settings offers it because the global default is
    /// chosen before a provider is known, but Claude would take it straight to
    /// `--effort minimal`.
    func testCodexOnlyLevelIsDroppedBeforeReachingClaude() async throws {
        let sent = try await effortReachingBackend(claudeBackend, provider: .claudeCode, effort: "minimal")
        XCTAssertEqual(sent, .some(nil), "Claude must be launched with no --effort rather than `minimal`")
    }

    /// The mirror case: `xhigh` is Claude's, and codex rejects its whole config
    /// on a bad enum — so this would fail the turn outright, not just be
    /// ignored. The sanitization is central, so the SDK-backed Codex client is
    /// handed the same already-cleaned value.
    func testClaudeOnlyLevelIsDroppedBeforeReachingCodex() async throws {
        let sent = try await effortReachingBackend(codexBackend, provider: .codex, effort: "xhigh")
        XCTAssertEqual(sent, .some(nil))
    }

    func testALevelTheProviderAcceptsIsForwardedUnchanged() async throws {
        let claude = try await effortReachingBackend(claudeBackend, provider: .claudeCode, effort: "xhigh")
        XCTAssertEqual(claude, .some("xhigh"))

        let codex = try await effortReachingBackend(codexBackend, provider: .codex, effort: "minimal")
        XCTAssertEqual(codex, .some("minimal"))
    }

    func testProviderSwitchClearsThePreviousModelsEffortImmediately() async throws {
        appState.selectedEffort = "auto"
        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        appState.setSessionEffort("minimal", in: window)
        XCTAssertEqual(appState.effectiveSessionEffort(in: window), "minimal")

        appState.setSessionModel("opus", provider: .claudeCode, in: window)
        XCTAssertNil(appState.effectiveSessionEffort(in: window))
        let sent = try await effortReachingBackend(
            claudeBackend,
            provider: .claudeCode,
            effort: appState.effectiveSessionEffort(in: window)
        )

        XCTAssertEqual(sent, .some(nil), "Claude must not be launched with --effort minimal")
    }

    func testACPEffortRequiresASelectedClient() async {
        let sanitized = await appState.sanitizedEffort("high", for: .acp)
        XCTAssertNil(sanitized)
    }

    // MARK: - The helper directly

    func testSanitizerLoadsLevelsItselfRatherThanTrustingAColdCache() async {
        XCTAssertTrue(
            appState.reasoningLevels(for: .codex).isEmpty,
            "Nothing has warmed the cache yet"
        )

        let sanitized = await appState.sanitizedEffort("minimal", for: .codex)

        XCTAssertEqual(sanitized, "minimal", "A cold cache must not reject a valid level")
    }

    func testNilEffortStaysNil() async {
        let sanitized = await appState.sanitizedEffort(nil, for: .claudeCode)
        XCTAssertNil(sanitized)
    }

    // MARK: - `/effort` before any picker has loaded levels

    /// `handleNativeSlashCommand` can run before the composer or the ⌘ sheet has
    /// warmed the cache. An unloaded provider reports no levels, which would
    /// reject every level — including valid ones — and silently reset to Auto.
    func testEffortSlashCommandKeepsAValidLevelOnAColdCache() async {
        XCTAssertTrue(appState.reasoningLevels(for: .claudeCode).isEmpty)

        let handled = await appState.handleNativeSlashCommand("/effort high", in: window)

        XCTAssertTrue(handled)
        XCTAssertEqual(appState.effectiveSessionEffort(in: window), "high")
    }

    func testEffortSlashCommandStillRejectsALevelTheProviderLacks() async {
        window.sessionModel = nil
        appState.selectedAgentProvider = .codex

        let handled = await appState.handleNativeSlashCommand("/effort max", in: window)

        XCTAssertTrue(handled)
        XCTAssertNil(window.sessionEffort, "`max` is Claude's; a Codex thread resets to Auto")
    }
}
