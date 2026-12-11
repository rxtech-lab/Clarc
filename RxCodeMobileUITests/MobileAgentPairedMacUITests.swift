import RxCodeCore
import RxCodeSync
import XCTest

final class MobileAgentPairedMacUITests: XCTestCase {
    @MainActor
    func testSwitchesMacFromAgentMoreWithoutLeavingAgentTab() throws {
        continueAfterFailure = false
        let first = AgentProfile(name: "Demo Desk Agent")
        let second = AgentProfile(name: "Demo Studio Agent")
        var firstFixtures = MockFixtures.standard()
        firstFixtures.agentHub = AgentHubSnapshot(agents: [.init(profile: first, modelLabel: "Codex")])
        var secondFixtures = MockFixtures.standard()
        secondFixtures.agentHub = AgentHubSnapshot(agents: [.init(profile: second, modelLabel: "Codex")])
        let desk = MockRelayServer(fixtures: firstFixtures)
        let studio = MockRelayServer(fixtures: secondFixtures, desktopKeyByte: 0x63)
        try desk.start()
        defer { desk.stop() }
        try studio.start()
        defer { studio.stop() }

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", desk.relayURL,
            "-uitest-desktop-pubkey", desk.desktopPublicKeyHex,
            "-uitest-second-desktop-pubkey", studio.desktopPublicKeyHex,
            "-uitest-second-desktop-relay", studio.relayURL]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()

        let assistantPicker = app.buttons["assistant-picker"]
        XCTAssertTrue(assistantPicker.waitForExistence(timeout: 15))
        assistantPicker.tap()
        let deskAgent = app.buttons[first.name]
        XCTAssertTrue(deskAgent.waitForExistence(timeout: 15))
        deskAgent.tap()

        let actions = app.buttons["agent-actions-menu"]
        XCTAssertTrue(actions.waitForExistence(timeout: 20))
        actions.tap()
        let computers = app.buttons["agent-paired-macs"]
        XCTAssertTrue(computers.waitForExistence(timeout: 5))
        capture("rxcode-agent-more-paired-macs", app: app)
        computers.tap()

        let chooseMac = app.navigationBars["Paired Computers"]
        XCTAssertTrue(chooseMac.waitForExistence(timeout: 5))
        let studioMac = app.buttons["select-paired-mac-Studio Mac"]
        XCTAssertTrue(studioMac.exists)
        XCTAssertFalse(studioMac.isSelected)
        capture("rxcode-agent-paired-mac-picker", app: app)
        studioMac.tap()

        XCTAssertTrue(chooseMac.waitForNonExistence(timeout: 15))
        XCTAssertTrue(assistantPicker.waitForExistence(timeout: 15))
        assistantPicker.tap()
        let studioAgent = app.buttons[second.name]
        XCTAssertTrue(studioAgent.waitForExistence(timeout: 15))
        studioAgent.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        XCTAssertEqual(assistantPicker.value as? String, second.name)

        actions.tap()
        XCTAssertTrue(computers.waitForExistence(timeout: 5))
        computers.tap()
        XCTAssertTrue(chooseMac.waitForExistence(timeout: 5))
        XCTAssertTrue(studioMac.isSelected)
        capture("rxcode-agent-paired-mac-after-switch", app: app)
    }

    @MainActor
    private func capture(_ name: String, app: XCUIApplication) {
        let item = XCTAttachment(screenshot: app.screenshot())
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }
}
