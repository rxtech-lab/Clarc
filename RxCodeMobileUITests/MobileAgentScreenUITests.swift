import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

final class MobileAgentScreenUITests: XCTestCase {
    @MainActor
    func testFullScreenViewerForwardsKeyboardAndPointerInput() throws {
        continueAfterFailure = false
        let profile = AgentProfile(name: "Screen Test Agent")
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(agents: [AgentHubAgent(profile: profile, modelLabel: "Codex")],
                                             remoteAccess: .init(allowsViewing: true, allowsControl: true))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        app.buttons["assistant-picker"].tap()
        app.buttons[profile.name].tap()
        let actions = app.buttons["agent-actions-menu"]
        actions.tap()
        app.buttons["View Mac Screen"].tap()

        let sessionID = UUID()
        let frame = makeFrame(sessionID: sessionID)
        waitUntil { server.receivedScreenRequests.contains { $0.action == .start } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active), frame: frame)
        let viewer = app.descendants(matching: .any)["remote-mac-viewer"].firstMatch
        let display = viewer.images["Mac Screen"]
        XCTAssertTrue(display.waitForExistence(timeout: 5))
        XCTAssertEqual(display.frame.width, app.frame.width, accuracy: 2)
        XCTAssertFalse(viewer.navigationBars.firstMatch.exists)
        XCTAssertFalse(actions.isHittable)
        let keyboard = app.keyboards.firstMatch
        XCTAssertFalse(keyboard.exists)
        display.tap()

        app.buttons["Control"].tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .requestControl && $0.sessionID == sessionID } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active, controlGranted: true))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        // A fresh iPhone shows the system's QuickPath tutorial over the keys.
        let continueButton = app.buttons["Continue"].firstMatch
        if continueButton.exists && continueButton.isHittable { continueButton.tap() }
        XCTAssertFalse(viewer.textFields.firstMatch.exists)
        XCTAssertFalse(viewer.buttons["Type"].exists)
        for label in ["r", "x", "delete", "return"] {
            let key = keyboard.descendants(matching: .any)
                .matching(NSPredicate(format: "label ==[c] %@ OR identifier ==[c] %@", label, label)).firstMatch
            XCTAssertTrue(key.waitForExistence(timeout: 5), "Missing \(label) in \(keyboard.debugDescription)")
            key.tap()
        }
        waitUntil { server.receivedScreenInputs.count == 4 }
        let typing = XCTAttachment(screenshot: app.screenshot())
        typing.name = "Remote keyboard in portrait"
        typing.lifetime = .keepAlways
        add(typing)
        app.buttons["Hide Keyboard"].tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))

        XCUIDevice.shared.orientation = .landscapeLeft
        let fittedWidth = min(app.frame.width, app.frame.height * 1.6)
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(display.frame.width - fittedWidth) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 5), .completed)
        XCTAssertEqual(display.frame.height, fittedWidth / 1.6, accuracy: 2)
        display.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.6)).tap()
        waitUntil { server.receivedScreenInputs.count >= 5 }
        let inputs = server.receivedScreenInputs
        XCTAssertEqual(inputs.map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertTrue(inputs.allSatisfy { $0.sessionID == sessionID && $0.isWellFormed })
        XCTAssertEqual(inputs.map(\.kind), [.text, .text, .key, .key, .click])
        XCTAssertEqual(inputs.compactMap(\.text), ["r", "x"])
        XCTAssertEqual(inputs.compactMap(\.key), ["delete", "return"])
        XCTAssertEqual(try XCTUnwrap(inputs.last?.x), 0.25, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(inputs.last?.y), 0.6, accuracy: 0.01)

        app.buttons["Show Keyboard"].tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(display.frame.maxY, keyboard.frame.minY + 2)
        app.buttons["Release Control"].tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .releaseControl && $0.sessionID == sessionID } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Show Keyboard"].exists)
        app.buttons["Close Mac Screen"].tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        waitUntil { server.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == sessionID } }
    }

    @MainActor
    private func makeFrame(sessionID: UUID) -> ScreenFramePayload {
        let size = CGSize(width: 320, height: 200)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return ScreenFramePayload(sessionID: sessionID, seq: 1, displayID: 1, jpeg: jpeg, width: 320, height: 200)
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping @Sendable () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, file: file, line: line)
    }
}
