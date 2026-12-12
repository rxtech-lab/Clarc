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
        XCTAssertTrue(app.buttons[profile.name].waitForExistence(timeout: 10))
        app.buttons[profile.name].tap()
        let actions = app.buttons["agent-actions-menu"]
        actions.tap()
        app.buttons["agent-remoteDesktop"].tap()

        let sessionID = UUID()
        let displays = [
            ScreenShareDisplay(id: 1, name: "Built-in", width: 1512, height: 982),
            ScreenShareDisplay(id: 2, name: "Studio Display", width: 2560, height: 1440)
        ]
        let frame = makeFrame(sessionID: sessionID, seq: 1, displayID: 1)
        waitUntil { server.receivedScreenRequests.contains { $0.action == .start } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active, displays: displays, activeDisplayID: 1, captureMaxDimension: 1280, targetFramesPerSecond: 4), frame: frame)
        let viewer = app.descendants(matching: .any)["remote-mac-viewer"].firstMatch
        let display = viewer.images["Mac Screen"]
        XCTAssertTrue(display.waitForExistence(timeout: 5))
        XCTAssertEqual(display.frame.width, app.frame.width, accuracy: 2)
        XCTAssertFalse(viewer.navigationBars.firstMatch.exists)
        XCTAssertFalse(actions.isHittable)
        let keyboard = app.keyboards.firstMatch
        XCTAssertFalse(keyboard.exists)
        display.tap()
        let fittedHeight = display.frame.height
        display.pinch(withScale: 4, velocity: 3)
        waitUntil { display.frame.height > fittedHeight * 1.25 }
        display.pinch(withScale: 0.15, velocity: -2)
        waitUntil { abs(display.frame.height - fittedHeight) <= 2 }
        display.pinch(withScale: 4, velocity: 3)
        waitUntil { display.frame.height > fittedHeight * 1.25 }

        app.buttons["Stream Quality"].tap()
        let resolutionPicker = XCTAttachment(screenshot: app.screenshot())
        resolutionPicker.name = "Stream resolution choices"
        resolutionPicker.lifetime = .keepAlways
        add(resolutionPicker)
        app.buttons["4K"].tap()
        waitUntil {
            server.receivedScreenRequests.contains {
                $0.action == .setResolution && $0.sessionID == sessionID && $0.maxDimension == 3840 && $0.adaptiveResolution == false
            }
        }
        app.buttons["Stream Quality"].tap()
        app.buttons["Auto"].tap()
        waitUntil {
            server.receivedScreenRequests.contains {
                $0.action == .setResolution && $0.sessionID == sessionID && $0.adaptiveResolution == true
            }
        }
        for fps in [30, 4] {
            app.buttons["Stream Quality"].tap()
            app.buttons["remote-frame-rate-\(fps)"].tap()
            waitUntil {
                server.receivedScreenRequests.last(where: { $0.action == .setResolution })?.framesPerSecond == Double(fps)
            }
        }
        app.buttons["Choose Display"].tap()
        let displayPicker = XCTAttachment(screenshot: app.screenshot())
        displayPicker.name = "Display choices"
        displayPicker.lifetime = .keepAlways
        add(displayPicker)
        app.staticTexts["Studio Display"].tap()
        waitUntil {
            server.receivedScreenRequests.contains { $0.action == .selectDisplay && $0.sessionID == sessionID && $0.displayID == 2 }
        }
        let selected = ScreenShareStatePayload(sessionID: sessionID, status: .active, displays: displays, activeDisplayID: 2)
        server.sendScreenState(selected, frame: makeFrame(sessionID: sessionID, seq: 2, displayID: 1))
        XCTAssertTrue(display.waitForNonExistence(timeout: 5))
        server.sendScreenState(selected, frame: makeFrame(sessionID: sessionID, seq: 3, displayID: 2))
        XCTAssertTrue(display.waitForExistence(timeout: 5))
        waitUntil { abs(display.frame.height - fittedHeight) <= 2 }

        app.buttons["Control"].tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .requestControl && $0.sessionID == sessionID } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active, controlGranted: true, displays: displays, activeDisplayID: 2))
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

        let release = viewer.buttons["Release"]
        let showKeyboard = viewer.buttons["Show Keyboard"]
        XCTAssertGreaterThan(release.frame.midY, viewer.frame.midY)
        XCTAssertEqual(showKeyboard.frame.midY, release.frame.midY, accuracy: 2)

        display.pinch(withScale: 4, velocity: 3)
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        waitUntil { server.receivedScreenInputs.count == 5 }
        let beforePan = try XCTUnwrap(server.receivedScreenInputs.last?.x)
        let end = center.withOffset(CGVector(dx: -app.frame.width / 4, dy: 0))
        center.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        center.tap()
        waitUntil { server.receivedScreenInputs.count == 6 }
        let afterPan = try XCTUnwrap(server.receivedScreenInputs.last?.x)
        XCTAssertGreaterThan(afterPan, beforePan + 0.04)
        display.pinch(withScale: 0.15, velocity: -2)
        waitUntil { abs(display.frame.height - fittedHeight) <= 2 }

        let keepAlivesBeforeRotation = server.receivedScreenRequests.filter { $0.action == .keepAlive && $0.sessionID == sessionID }.count
        XCUIDevice.shared.orientation = .landscapeLeft
        let fittedWidth = min(app.frame.width, app.frame.height * 1.6)
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(display.frame.width - fittedWidth) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 5), .completed)
        XCTAssertEqual(display.frame.height, fittedWidth / 1.6, accuracy: 2)
        server.sendScreenState(.init(sessionID: sessionID, status: .active, controlGranted: true,
                                     displays: displays, activeDisplayID: 2),
                               frame: makeFrame(sessionID: sessionID, seq: 4, displayID: 2))
        waitUntil { server.receivedScreenFrameAcks.contains { $0.sessionID == sessionID && $0.seq == 4 } }
        waitUntil(timeout: 8) {
            server.receivedScreenRequests.filter { $0.action == .keepAlive && $0.sessionID == sessionID }.count > keepAlivesBeforeRotation
        }
        XCTAssertEqual(server.receivedScreenRequests.filter { $0.action == .start }.count, 1)
        XCTAssertFalse(server.receivedScreenRequests.contains { $0.action == .stop })
        display.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.6)).tap()
        waitUntil { server.receivedScreenInputs.count == 7 }
        let inputs = server.receivedScreenInputs
        XCTAssertEqual(inputs.map(\.seq), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertTrue(inputs.allSatisfy { $0.sessionID == sessionID && $0.displayID == 2 && $0.isWellFormed })
        XCTAssertEqual(inputs.map(\.kind), [.text, .text, .key, .key, .click, .click, .click])
        XCTAssertEqual(inputs.compactMap(\.text), ["r", "x"])
        XCTAssertEqual(inputs.compactMap(\.key), ["delete", "return"])
        XCTAssertEqual(try XCTUnwrap(inputs.last?.x), 0.25, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(inputs.last?.y), 0.6, accuracy: 0.01)

        app.buttons["Show Keyboard"].tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(display.frame.maxY, keyboard.frame.minY + 2)
        XCTAssertLessThanOrEqual(release.frame.maxY, keyboard.frame.minY + 2)
        release.tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .releaseControl && $0.sessionID == sessionID } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Show Keyboard"].exists)
        app.buttons["Close Mac Screen"].tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        waitUntil { server.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == sessionID } }
        XCTAssertEqual(server.receivedScreenRequests.filter { $0.action == .stop }.count, 1)
    }

    @MainActor
    private func makeFrame(sessionID: UUID, seq: UInt64, displayID: UInt32) -> ScreenFramePayload {
        let size = CGSize(width: 320, height: 200)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return ScreenFramePayload(sessionID: sessionID, seq: seq, displayID: displayID, jpeg: jpeg, width: 320, height: 200)
    }

    private func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping @Sendable () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, file: file, line: line)
    }
}
