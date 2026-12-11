import XCTest

final class AgentHubUITests: XCTestCase {
    @MainActor
    func testCreateAgentAndRestoreItWhenReopeningAgents() throws {
        continueAfterFailure = false
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
        app.launchEnvironment = ["RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UI_TESTING": "1"]
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-AppleLanguages", "(en)", "-ApplePersistenceIgnoreState", "YES",
            "-showMenuBarExtra", "NO", "-SUEnableAutomaticChecks", "NO", "-agentHubSidebarVisible", "YES",
        ]
        func launch() {
            app.launch()
            let releaseNotes = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
            if releaseNotes.waitForExistence(timeout: 3) { releaseNotes.buttons["xmark"].click() }
        }
        launch()
        let agents = app.buttons["general-route-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["general-route-chat"].exists)
        agents.click()
        let backToAgents = app.buttons["agents-back-to-team"]
        XCTAssertTrue(backToAgents.waitForExistence(timeout: 10))
        backToAgents.click()
        app.buttons["New Agent"].firstMatch.click()
        let name = app.sheets.textFields["agent-profile-name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Studio Assistant")
        app.sheets.buttons["Save"].click()
        let profile = app.descendants(matching: .any)["agent-profile-Studio Assistant"].firstMatch
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        profile.click()
        app.descendants(matching: .any)["agent-memory"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["No Memory Yet"].firstMatch.waitForExistence(timeout: 5))

        let conversations = app.buttons["agents-conversations"]
        let agentChat = app.buttons["agent-chat"]
        conversations.click()
        XCTAssertTrue(backToAgents.waitForExistence(timeout: 5))
        agents.click()
        XCTAssertTrue(agentChat.waitForExistence(timeout: 5))

        app.buttons["general-route-tasks"].click()
        agents.click()
        XCTAssertTrue(agentChat.waitForExistence(timeout: 5))

        app.terminate()
        launch()
        XCTAssertTrue(agents.waitForExistence(timeout: 30))
        agents.click()
        XCTAssertTrue(agentChat.waitForExistence(timeout: 10))

        // Agent actions live outside the Settings window's view hierarchy.
        let actions = app.menuButtons["ellipsis.circle"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.click()
        let memorySettings = app.menuItems["Agent Memory Database…"].firstMatch
        XCTAssertTrue(memorySettings.waitForExistence(timeout: 5))
        memorySettings.click()

        let settings = app.windows["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let heading = settings.staticTexts["Agent Memory Database"].firstMatch
        XCTAssertTrue(heading.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let screenshot = XCTAttachment(screenshot: settings.screenshot())
        screenshot.name = "Agent Memory Database settings"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
