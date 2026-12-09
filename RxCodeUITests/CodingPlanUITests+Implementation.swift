import XCTest

extension CodingPlanUITests {
    func testImplementPlanTwiceWithDifferentModelsAndViewFullPlan() throws {
        try launchFixture()
        control("composer-add-menu").click()
        control("composer-plan-mode").click()
        let goal = app.textViews["coding-plan-goal"].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 8))
        goal.click()
        enterText("Plan backup retention.", in: goal)
        app.buttons["coding-plan-start"].click()
        let answer = app.sheets.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Two copies")).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 30), app.debugDescription)
        answer.click()
        app.sheets.buttons["Submit"].click()
        let implement = app.buttons["coding-plan-implement"]
        XCTAssertTrue(implement.waitForExistence(timeout: 20))
        implement.click()
        let model = control("coding-plan-implementation-model")
        let effort = control("coding-plan-implementation-effort")
        XCTAssertEqual(model.value as? String, "fixture-model")
        XCTAssertFalse(effort.exists)
        model.click()
        app.menuItems["Sonnet"].firstMatch.click()
        // Claude reports its levels from the installed CLI. CI hosts may have only the ACP fixture.
        if effort.waitForExistence(timeout: 5) {
            effort.click()
            app.menuItems["High"].firstMatch.click()
            XCTAssertEqual(effort.value as? String, "High")
        }
        model.click()
        app.menuItems["fixture-model"].firstMatch.click()
        XCTAssertFalse(effort.exists)
        app.buttons["coding-plan-confirm-implementation"].click()
        let fullPlan = app.buttons["implementation-message-full-plan"]
        XCTAssertTrue(fullPlan.waitForExistence(timeout: 10))
        XCTAssertFalse(text("Keep two backup copies.", in: app).exists)
        fullPlan.click()
        XCTAssertTrue(text("Keep two backup copies.", in: app.sheets.firstMatch).waitForExistence(timeout: 5))
        app.sheets.buttons["Done"].click()

        let groupToggle = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history-plan-disclosure-")).firstMatch
        XCTAssertTrue(groupToggle.waitForExistence(timeout: 5))
        let parentID = String(groupToggle.identifier.dropFirst("history-plan-disclosure-".count))
        let planRow = control("history-thread-\(parentID)")
        planRow.click()
        XCTAssertTrue(implement.waitForExistence(timeout: 10))
        implement.click()
        model.click()
        app.menuItems["alternate-model"].firstMatch.click()
        app.buttons["coding-plan-confirm-implementation"].click()
        XCTAssertTrue(fullPlan.waitForExistence(timeout: 10))
        let history = control("agents-conversation-history")
        func implementationRow(_ model: String) -> XCUIElement {
            history.staticTexts.matching(NSPredicate(format: "(value CONTAINS 'Implementation' AND value CONTAINS %@) OR (label CONTAINS 'Implementation' AND label CONTAINS %@)", model, model)).firstMatch
        }
        XCTAssertTrue(implementationRow("alternate-model").waitForExistence(timeout: 5), history.debugDescription)
        XCTAssertTrue(implementationRow("fixture-model").exists)
        groupToggle.click()
        XCTAssertTrue(implementationRow("alternate-model").waitForNonExistence(timeout: 5))
        groupToggle.click()
        XCTAssertTrue(implementationRow("alternate-model").waitForExistence(timeout: 5))
    }
}
