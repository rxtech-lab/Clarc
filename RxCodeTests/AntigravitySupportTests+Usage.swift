import Foundation
import XCTest
import RxAgentClients
import RxCodeCore
@testable import RxCode

extension AntigravitySupportTests {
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
        XCTAssertEqual(appState.selectedAgentProvider, .acp)
        XCTAssertEqual(appState.selectedACPClientId, "antigravity")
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
