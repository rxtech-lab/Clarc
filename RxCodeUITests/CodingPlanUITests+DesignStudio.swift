import AppKit
import XCTest

@MainActor final class DesignStudioUITests: XCTestCase {
    private let app = XCUIApplication()
    private let id = UUID()
    private let support = FileManager.default.temporaryDirectory.appending(path: "DesignStudioUI-\(UUID())")
    private func item(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func launch(twoVersions: Bool = false) throws {
        continueAfterFailure = false
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample.rxdesign", withExtension: "json"))
        app.launchEnvironment = ["RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UI_TESTING": "1", "RXCODE_UNIT_TESTING": "1",
                                 "RXCODE_DESIGN_PLAN": id.uuidString, "RXCODE_DESIGN_FIXTURE": fixture.path,
                                 "RXCODE_DESIGN_SIM_FIXTURE": "1", "RXCODE_DESIGN_TWO_VERSIONS": twoVersions ? "1" : "0"]
        app.launchArguments = ["-onboardingCompleted", "YES", "-showMenuBarExtra", "NO", "-AppleLanguages", "(en)",
                               "-AppleLocale", "en_US", "-ApplePersistenceIgnoreState", "YES", "-com.apple.TipKit.HideAllTips", "1",
                               "-SUEnableAutomaticChecks", "NO"]
        addTeardownBlock { @MainActor [app, support] in
            app.terminate()
            try FileManager.default.removeItem(at: support)
        }
        openPlan()
    }

    private func openPlan() {
        app.launch()
        app.activate()
        let new = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if new.waitForExistence(timeout: 2) { new.buttons["xmark"].click() }
        let chat = item("general-route-chat")
        XCTAssertTrue(chat.waitForExistence(timeout: 25))
        chat.click()
        if !item("open-design-studio").exists {
            let row = item("history-thread-\(id.uuidString)")
            if !row.waitForExistence(timeout: 2) { item("global-chat-sidebar-toggle").click() }
            XCTAssertTrue(row.waitForExistence(timeout: 8), app.windows.firstMatch.debugDescription)
            row.click()
        }
        XCTAssertTrue(app.staticTexts["3 screens"].firstMatch.waitForExistence(timeout: 8))
        item("open-design-studio").click()
        XCTAssertTrue(item("design-canvas-frame").waitForExistence(timeout: 12))
    }

    private func menu(_ id: String, choose title: String) {
        item(id).click()
        let entry = app.menuItems[title].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 4), app.debugDescription)
        entry.click()
    }

    private func switchSegment(_ title: String, picker: String) {
        let target = item(picker).descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR title == %@", title, title)).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 3), item(picker).debugDescription)
        target.click()
    }

    private func saveComment(_ text: String) {
        let field = item("design-comment-text")
        XCTAssertTrue(field.waitForExistence(timeout: 4), app.debugDescription)
        field.click()
        field.typeText(text)
        item("design-save-comment").click()
        XCTAssertTrue(item("studio-chat-queued").waitForExistence(timeout: 3), "The comment waits in the chat sidebar.")
    }

    func testQuickCanvasCommentsApprovalAndRelaunch() throws {
        try launch()
        let node = item("design-node-favorites")
        XCTAssertTrue(node.waitForExistence(timeout: 4))
        node.coordinate(withNormalizedOffset: .init(dx: 0.6, dy: 0.5)).rightClick()
        saveComment("Keep this label")
        let row = item("design-tree-favorites")
        if !row.exists {
            let root = app.outlineRows.containing(.button, identifier: "design-tree-library").firstMatch
            root.disclosureTriangles.firstMatch.click()
        }
        XCTAssertTrue(row.isSelected, "The canvas selected the favorites node in the layout tree.")
        row.click()
        saveComment("Use a visible switch")
        XCTAssertTrue(row.isSelected, "The tree kept the same node selected.")
        XCTAssertEqual(item("design-issues").label, "Issues (2)")
        switchSegment("Interact", picker: "design-interaction")
        let old = String(describing: node.value)
        node.click()
        XCTAssertNotEqual(String(describing: node.value), old)
        item("design-node-open-book").click()
        XCTAssertTrue(item("design-node-chapter-one").waitForExistence(timeout: 5))
        XCTAssertTrue(item("design-screen-book").isSelected)
        item("design-node-edit-book").click()
        XCTAssertTrue(item("design-node-done").waitForExistence(timeout: 4))
        item("design-node-done").click()
        item("design-approve").click()
        XCTAssertEqual(item("design-approve").label, "Approved")
        app.terminate()
        openPlan()
        XCTAssertEqual(item("design-approve").label, "Approved")
        XCTAssertEqual(item("design-issues").label, "Issues (2)")
        item("design-issues").click()
        for note in ["Keep this label", "Use a visible switch"] {
            let saved = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", note, note))
            XCTAssertTrue(saved.firstMatch.exists, note)
        }
    }

    func testDevicesAndSimulatorProgressAndApprovalMismatch() throws {
        try launch(twoVersions: true)
        var sizes: [CGSize] = []
        for device in ["Mac", "iPhone", "iPad", "iPhone Duo"] {
            menu("design-device", choose: device)
            let size = item("design-canvas-frame").frame.size
            XCTAssertFalse(sizes.contains(size), "\(device) used \(size)")
            sizes.append(size)
        }
        XCTAssertTrue(item("design-canvas-hinge").exists)
        menu("design-versions", choose: "v1 · Reading Library")
        switchSegment("Simulator", picker: "design-mode")
        XCTAssertTrue(item("design-tree-library").exists && item("design-issues").exists && item("design-approve").exists)
        item("design-simulator-device").click()
        XCTAssertFalse(app.menuItems["Mac"].exists || app.menuItems["iPhone Duo"].exists)
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["Boot Fixture iPhone"].click()
        let card = item("coding-plan-document")
        for status in ["Booting Fixture iPhone…", "Installing player…", "Loading v1 in Simulator…", "Simulator: Viewing v1"] {
            XCTAssertTrue(card.staticTexts[status].firstMatch.waitForExistence(timeout: 12), status)
            XCTAssertTrue(item("open-design-studio").isEnabled && item("coding-plan-implement").isEnabled)
        }
        menu("design-versions", choose: "v2 · Reading Library")
        item("design-approve").click()
        XCTAssertTrue(app.staticTexts["Simulator is showing v1. Approve v2 anyway?"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Approve"].firstMatch.click()
        XCTAssertEqual(item("design-approve").label, "Approved")
        switchSegment("Quick", picker: "design-mode")
        XCTAssertTrue(item("design-canvas-hinge").waitForExistence(timeout: 4))
    }
}

