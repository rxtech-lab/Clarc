import AppKit
import XCTest

extension CodingPlanUITests {
    func testReopenInterruptedPlanFromProjectSidebarWithGoalTranscript() throws {
        let projectID = UUID().uuidString
        try launchFixture(projectID: projectID, environment: [
            "RXCODE_DESIGN_PLAN": UUID().uuidString,
            "RXCODE_INTERRUPTED_PLAN_PROJECT": projectID
        ])
        app.terminate()
        app.launch()
        app.activate()
        let expand = app.buttons["Expand chats in Test Repository"]
        let collapse = app.buttons["Collapse chats in Test Repository"]
        XCTAssertTrue(app.buttons["general-route-agents"].waitForExistence(timeout: 25))
        if expand.exists { expand.click() }
        XCTAssertTrue(collapse.waitForExistence(timeout: 5))
        let projects = app.scrollViews.containing(.button, identifier: "Collapse chats in Test Repository").firstMatch
        let row = text("Plan backups", in: projects)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        let ok = app.buttons["OK"].firstMatch
        if ok.waitForExistence(timeout: 3) { ok.click() }
        XCTAssertTrue(control("coding-plan-workspace").waitForExistence(timeout: 10))
        XCTAssertTrue(control("coding-plan-versions").exists)
        XCTAssertTrue(app.buttons["coding-plan-resume"].exists)
        XCTAssertFalse(app.textViews["chat-input-text-view"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Reopened interrupted project plan"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testReopenSavedPlanFromHistoryWithoutChatTranscript() throws {
        let planID = UUID().uuidString
        try launchFixture(environment: ["RXCODE_DESIGN_PLAN": planID, "RXCODE_DESIGN_EMPTY_PLAN": "1"])

        app.terminate()
        let transcript = support.appendingPathComponent("sessions").appendingPathComponent("\(planID).json")
        try FileManager.default.removeItem(at: transcript)

        app.launch()
        app.activate()
        let agents = app.buttons["general-route-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 25))
        agents.click()
        let history = control("agents-conversation-history")
        if !history.waitForExistence(timeout: 3) { app.buttons["agent-hub-sidebar-toggle"].click() }
        let row = history.descendants(matching: .any)["history-thread-\(planID)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()

        XCTAssertTrue(control("coding-plan-workspace").waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["coding-plan-implement"].exists)
    }
}
