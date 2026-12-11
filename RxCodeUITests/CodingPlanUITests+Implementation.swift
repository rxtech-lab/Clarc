import XCTest

extension CodingPlanUITests {
    func testImplementationModelMenuSurvivesReasoningDiscovery() throws {
        try launchFixture(holdImplementationProbe: true)
        control("composer-add-menu").click()
        control("composer-plan-mode").click()
        let goal = app.textViews["coding-plan-goal"].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 8))
        goal.click()
        enterText("Plan settings persistence.", in: goal)
        app.buttons["coding-plan-start"].click()

        let implement = app.buttons["coding-plan-implement"]
        XCTAssertTrue(implement.waitForExistence(timeout: 25))
        implement.click()
        let model = control("coding-plan-implementation-model")
        let effort = control("coding-plan-implementation-effort")
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        XCTAssertEqual(model.value as? String, "fixture-model")
        XCTAssertFalse(effort.exists)
        attachImplementationScreenshot("rxcode-plan-model-macos-sheet")

        model.click()
        let alternate = app.menuItems["alternate-model"].firstMatch
        XCTAssertTrue(alternate.waitForExistence(timeout: 5))
        alternate.click()
        let probeStarted = implementationProbeGate.deletingPathExtension().appendingPathExtension("started")
        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: probeStarted.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [started], timeout: 6), .completed)
        XCTAssertEqual(model.value as? String, "alternate-model")
        XCTAssertFalse(effort.exists)

        model.click()
        let original = app.menuItems["fixture-model"].firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        attachImplementationScreenshot("rxcode-plan-model-macos-open-before-update")
        try Data().write(to: implementationProbeGate)

        XCTAssertTrue(effort.waitForExistence(timeout: 6), "Reasoning discovery should update the implementation sheet")
        XCTAssertTrue(original.exists, "The model dropdown closed while reasoning discovery updated the sheet")
        XCTAssertTrue(alternate.exists)
        XCTAssertEqual(model.value as? String, "alternate-model")
        attachImplementationScreenshot("rxcode-plan-model-macos-open-after-update")

        original.click()
        XCTAssertEqual(model.value as? String, "fixture-model")
        XCTAssertFalse(effort.exists)
        model.click()
        alternate.click()
        XCTAssertEqual(model.value as? String, "alternate-model")
        XCTAssertTrue(effort.waitForExistence(timeout: 5))
        effort.click()
        app.menuItems["Deep"].firstMatch.click()
        XCTAssertEqual(effort.value as? String, "Deep")
        app.buttons["coding-plan-confirm-implementation"].click()
        XCTAssertTrue(app.buttons["implementation-message-full-plan"].waitForExistence(timeout: 10))
        XCTAssertTrue(text("Implementation complete using alternate-model with deep effort.", in: app).waitForExistence(timeout: 10))
    }

    private func attachImplementationScreenshot(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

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
