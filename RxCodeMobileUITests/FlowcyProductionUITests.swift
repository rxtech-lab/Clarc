import RxCodeCore
import RxCodeSync
import XCTest

final class FlowcyProductionUITests: XCTestCase {
    @MainActor
    func testAgentApprovalLinkOpensTheThreadInThePairedWorkspace() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Approval Agent")
        let project = Project(id: UUID(), name: "Approval Project", path: "/tmp/approval-project")
        let agentThread = "approval-agent"
        let workerThread = "approval-worker"
        let link = ThreadDeepLink(sessionID: workerThread, projectID: project.id)
        let sessions = [
            SessionSummary(id: agentThread, projectId: agent.id, title: agent.name, updatedAt: .now,
                           isPinned: false, isArchived: false),
            SessionSummary(id: workerThread, projectId: project.id, title: "Worker Thread", updatedAt: .now,
                           isPinned: false, isArchived: false),
        ]
        let workerMessage = "This is the worker conversation."
        let fixtures = MockFixtures(projects: [project], sessions: sessions, branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [
                                        agentThread: [ChatMessage(role: .assistant, content: "[Review approval](\(link.url.absoluteString))")],
                                        workerThread: [ChatMessage(role: .assistant, content: workerMessage)],
                                    ], agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: agentThread)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()

        let bubble = app.descendants(matching: .any)["agent-bubble-incoming"].firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10))
        let approvalLink = app.links["Review approval"].firstMatch
        if approvalLink.exists {
            approvalLink.tap()
        } else {
            // The combined bubble can expose the link text as part of its label.
            bubble.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
                .withOffset(CGVector(dx: 34, dy: 0)).tap()
        }

        XCTAssertTrue(app.staticTexts[workerMessage].firstMatch.waitForExistence(timeout: 15))
    }

    @MainActor
    func testLocalAndCloudAgentLayoutAndLocalEmail() throws {
        continueAfterFailure = false
        let profile = AgentProfile(name: "Planner")
        let id = "planner-\(UUID().uuidString)"
        let agent = AgentHubAgent(profile: profile, modelLabel: "Codex", primarySessionId: id)
        let session = SessionSummary(id: id, projectId: profile.id, title: profile.name, updatedAt: .now,
                                     isPinned: false, isArchived: false)
        let reply = "The build passed. The preview is ready."
        let date = try Date("2026-01-01T00:00:00Z", strategy: .iso8601)
        var question = ChatMessage(role: .user, content: "How did the build go?", timestamp: date)
        question.agentHasRead = false
        let messages = [question, ChatMessage(role: .assistant, content: reply, timestamp: date.addingTimeInterval(1))]
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [id: messages],
                                    agentHub: AgentHubSnapshot(agents: [agent]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let planner = app.buttons[profile.name]
        XCTAssertTrue(planner.waitForExistence(timeout: 10))
        planner.tap()
        let picker = app.buttons["assistant-picker"]
        let local = app.textViews["chat-input"]
        XCTAssertTrue(local.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[reply].firstMatch.waitForExistence(timeout: 10))
        let localFrame = local.frame
        let localReply = app.staticTexts[reply].firstMatch.frame
        let titleX = picker.frame.minX
        capture("Planner Local Chat")
        app.buttons["agent-actions-menu"].tap()
        let email = app.buttons["agent-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        let assign = app.buttons["Assign Email Address…"]
        XCTAssertTrue(assign.waitForExistence(timeout: 5))
        assign.tap()
        let field = app.textFields["Email name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("planner")
        app.buttons["Save"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["planner@agents.example"].waitForExistence(timeout: 5))
        capture("Planner Email")
        app.buttons["Done"].firstMatch.tap()
        picker.tap()
        app.buttons["cloud-agent-nova"].tap()
        let cloud = app.textViews["flowcy-agent-composer"]
        XCTAssertTrue(cloud.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[reply].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(cloud.frame.width, localFrame.width, accuracy: 1)
        XCTAssertEqual(cloud.frame.minX, localFrame.minX, accuracy: 1)
        XCTAssertEqual(cloud.frame.minY, localFrame.minY, accuracy: 1)
        XCTAssertEqual(picker.frame.minX, titleX, accuracy: 1)
        capture("Nova Cloud Chat")
        let cloudReply = app.staticTexts[reply].firstMatch.frame
        XCTAssertEqual(cloudReply.minX, localReply.minX, accuracy: 1)
        XCTAssertEqual(cloudReply.minY, localReply.minY, accuracy: 1)
        XCTAssertEqual(cloudReply.width, localReply.width, accuracy: 1)
        XCTAssertEqual(cloudReply.height, localReply.height, accuracy: 1)
    }

    @MainActor
    func testSelectingPairedAgentsLoadsAndRetriesTheirConversations() throws {
        continueAfterFailure = false
        let saved = AgentProfile(name: "History Agent")
        let missing = AgentProfile(name: "Recovery Agent")
        let savedID = "saved-thread"
        // A prior run's recovered transcript would bypass the missing-history retry.
        let missingID = "missing-thread-\(UUID().uuidString)"
        let conversations = [(saved, savedID), (missing, missingID)]
        let agents = conversations.map { profile, id in
            AgentHubAgent(profile: profile, modelLabel: "Codex", primarySessionId: id)
        }
        let sessions = conversations.map { profile, id in
            SessionSummary(id: id, projectId: profile.id, title: profile.name, updatedAt: .now, isPinned: false, isArchived: false)
        }
        let savedMessage = ChatMessage(role: .user, content: "Saved agent conversation")
        // Keep the first message offscreen even on a 13-inch iPad.
        let earlierMessages = (1...44).map { ChatMessage(role: .user, content: "Earlier agent message \($0)") }
        let fixtures = MockFixtures(projects: [], sessions: sessions, branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [savedID: earlierMessages + [savedMessage]],
                                    agentHub: AgentHubSnapshot(agents: agents))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let picker = app.buttons["assistant-picker"]
        let nova = app.buttons["cloud-agent-nova"]
        XCTAssertTrue(app.buttons[saved.name].waitForExistence(timeout: 10))
        XCTAssertTrue(nova.waitForExistence(timeout: 5))
        XCTAssertTrue(nova.label.contains("Cloud"))
        XCTAssertFalse(app.buttons[saved.name].label.contains("Cloud"))
        XCTAssertTrue(app.navigationBars["Agents"].exists)
        capture("Unified Agents")
        app.buttons[saved.name].tap()
        XCTAssertTrue(app.staticTexts[savedMessage.content].firstMatch.waitForExistence(timeout: 10))

        capture("Local Direct Chat")
        let transcript = app.descendants(matching: .any)["chat-message-list"].firstMatch
        let firstMessage = app.staticTexts[earlierMessages[0].content].firstMatch
        XCTAssertFalse(firstMessage.isHittable)
        for _ in 0..<5 where !firstMessage.isHittable {
            transcript.swipeDown()
        }
        XCTAssertTrue(firstMessage.isHittable)
        XCTAssertFalse(app.descendants(matching: .any)["user-message-slider"].exists)

        picker.tap()
        app.buttons[missing.name].tap()
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts[savedMessage.content].firstMatch.exists)
        let recovered = ChatMessage(role: .user, content: "Recovered agent conversation")
        server.setMessages([recovered], for: missingID)
        retry.tap()
        XCTAssertTrue(app.staticTexts[recovered.content].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(retry.exists)

        picker.tap()
        XCTAssertTrue(nova.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons[saved.name].exists)
        XCTAssertFalse(app.buttons["Cloud Agents"].exists)
        capture("Switch Agent")
        nova.tap()
        XCTAssertTrue(app.textViews["flowcy-agent-composer"].waitForExistence(timeout: 10))
        XCTAssertEqual(picker.value as? String, "Nova")
        picker.tap()
        XCTAssertTrue(app.buttons[saved.name].waitForExistence(timeout: 5))
        XCTAssertTrue(nova.exists)
        app.buttons["New Agent"].tap()
        XCTAssertTrue(app.buttons["New Mac Agent"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["new-cloud-agent"].exists)
    }

    @MainActor
    func testDashboardWithoutPairingAndRootNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        XCTAssertTrue(app.buttons["flowcy-remote-menu"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["view-tasks-offline"].exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Cloud Project'")).firstMatch.waitForExistence(timeout: 15))
        capture("Flowcy Projects")
        app.buttons["Projects"].firstMatch.tap()
        let project = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'flowcy-project-' ")).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Select a Feature"].exists)
        capture("Flowcy Project Directory")
        project.tap()
        XCTAssertTrue(app.scrollViews["flowcy-project-overview"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Task Progress"].waitForExistence(timeout: 10))
        let newTask = app.buttons["New Task"]
        XCTAssertTrue(newTask.isEnabled)
        newTask.tap()
        XCTAssertTrue(app.textFields["task-form-title"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.scrollViews["flowcy-project-overview"].waitForExistence(timeout: 5))
        capture("Flowcy Project Overview")
        let closeProject = app.buttons["flowcy-close-project"]
        if !closeProject.isHittable {
            // Compact layouts first pop the overview to the workspace's feature list.
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(closeProject.waitForExistence(timeout: 5))
        closeProject.tap()
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Projects"].exists)
        project.tap()
        XCTAssertTrue(app.scrollViews["flowcy-project-overview"].waitForExistence(timeout: 5))
        // Root tabs are behind the project's full-screen workspace.
        if !closeProject.isHittable {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(closeProject.waitForExistence(timeout: 5))
        closeProject.tap()
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Integrations"].waitForExistence(timeout: 5))
        capture("Flowcy Settings")
        app.buttons["Integrations"].tap()
        XCTAssertTrue(app.buttons["Notifications"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Webhooks"].exists)
        XCTAssertTrue(app.buttons["Repository Setup"].exists)
        if !app.buttons["flowcy-settings-account"].isHittable {
            app.navigationBars["Integrations"].buttons.element(boundBy: 0).tap()
        }
        app.buttons["flowcy-settings-account"].tap()
        XCTAssertTrue(app.staticTexts["Appearance"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Sign Out"].exists)
        capture("Flowcy Settings Detail")
    }

    @MainActor
    func testAgentNavigationWithoutTools() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        XCTAssertTrue(app.buttons["flowcy-cloud-group-cloud-group-studio"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["cloud-agent-nova"].exists)
        XCTAssertTrue(app.buttons["cloud-agent-sage"].exists)
        XCTAssertFalse(app.buttons["assistant-picker"].exists)
        XCTAssertFalse(app.textViews["flowcy-agent-composer"].exists)
        XCTAssertFalse(app.buttons["Flowcy Tools"].exists)
        capture("Agents Without Pairing")
        app.buttons["flowcy-remote-menu"].firstMatch.tap()
        let connect = app.buttons["Connect New Remote"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["Pair with your Mac"].waitForExistence(timeout: 5))
        capture("Flowcy Pairing Sheet")
    }

    @MainActor
    func testCloudAgentEventSettingsWithoutPairedMac() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let nova = app.buttons["cloud-agent-nova"]
        XCTAssertTrue(nova.waitForExistence(timeout: 10))
        nova.tap()
        let actions = app.buttons["agent-actions-menu"]
        func openEvents() {
            XCTAssertTrue(actions.waitForExistence(timeout: 10))
            actions.tap()
            let events = app.buttons["agent-events"]
            XCTAssertTrue(events.waitForExistence(timeout: 5))
            events.tap()
        }
        openEvents()
        let issues = app.switches["agent-event-github_issue"].firstMatch
        XCTAssertTrue(issues.waitForExistence(timeout: 5))
        XCTAssertEqual(issues.value as? String, "0")
        issues.switches.firstMatch.tap()
        XCTAssertTrue(issues.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertEqual(issues.value as? String, "1")
        capture("Cloud Agent Events")
        app.buttons["Done"].firstMatch.tap()
        openEvents()
        XCTAssertTrue(issues.waitForExistence(timeout: 5))
        XCTAssertEqual(issues.value as? String, "1")
        XCTAssertEqual(app.switches["agent-event-webhook"].firstMatch.value as? String, "1")
        app.buttons["Manage Webhook…"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Replace Webhook Token…"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testCloudAgentCapacitySheetAndEditor() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let nova = app.buttons["cloud-agent-nova"]
        XCTAssertTrue(nova.waitForExistence(timeout: 10))
        nova.tap()
        let actions = app.buttons["agent-actions-menu"]
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["assistant-picker"].exists)
        XCTAssertFalse(app.buttons["Mention Agent"].exists)
        capture("Cloud Direct Chat")
        actions.tap()
        let edit = app.buttons["agent-editAgent"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["agent-memory"].exists)
        XCTAssertFalse(app.buttons["agent-remoteDesktop"].exists)
        XCTAssertFalse(app.buttons["agent-setup"].exists)
        XCTAssertFalse(app.buttons["agent-stop"].exists)
        capture("Cloud Agent Actions")
        edit.tap()
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["agent-editor-name"].value as? String, "Nova")
        capture("Cloud Agent Editor")
    }

    @MainActor
    func testCreateCloudAgentWithoutPairedDesktop() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let create = app.buttons["new-cloud-agent"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        create.tap()
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        capture("New Cloud Agent")
        name.tap()
        name.typeText("Atlas")
        app.buttons["Create"].tap()
        XCTAssertTrue(app.buttons["assistant-picker"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["assistant-picker"].value as? String, "Atlas")
        XCTAssertTrue(app.textViews["flowcy-agent-composer"].waitForExistence(timeout: 5))
        app.buttons["assistant-picker"].tap()
        let atlas = app.buttons["cloud-agent-created"]
        XCTAssertTrue(atlas.waitForExistence(timeout: 5))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("atlas")
        XCTAssertTrue(app.buttons["cloud-agent-nova"].waitForNonExistence(timeout: 5))
        atlas.tap()
        XCTAssertTrue(app.buttons["assistant-picker"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["assistant-picker"].value as? String, "Atlas")
    }

    @MainActor
    func testCloudGroupMentionsWithoutPairedDesktop() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let agent = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 15))
        agent.tap()
        let group = app.buttons["flowcy-cloud-group-cloud-group-studio"]
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        group.tap()
        let composer = app.textViews["flowcy-agent-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        composer.tap()
        composer.typeText("@")
        let nova = app.buttons["Nova"]
        XCTAssertTrue(nova.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Sage"].exists)
        capture("Group Agent Suggestions")
        nova.tap()
        XCTAssertTrue(app.buttons["flowcy-agent-send"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova ")
        app.buttons["Mention Agent"].tap()
        let sage = app.buttons["Sage"]
        XCTAssertTrue(sage.waitForExistence(timeout: 5))
        sage.tap()
        XCTAssertTrue(sage.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova @sage ")
    }

    @MainActor
    func testProjectCardsDragHideRestoreAndPersist() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-project-cards"]
        app.launch()
        let denyNotifications = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons
            .matching(NSPredicate(format: "label IN %@", ["Don’t Allow", "Don't Allow"])).firstMatch
        if denyNotifications.waitForExistence(timeout: 5) { denyNotifications.tap() }
        let controls = app.buttons["tasks-project-cards"]
        XCTAssertTrue(controls.waitForExistence(timeout: 15))
        controls.tap()
        XCTAssertTrue(app.buttons["tasks-project-visibility-A0000000-0000-0000-0000-000000000001"].waitForExistence(timeout: 10))
        for name in ["Alpha Project", "Beta Project"] {
            let show = app.buttons["Show " + name]
            if show.exists { show.tap() }
        }
        app.buttons["Done"].tap()

        let alpha = app.descendants(matching: .any)["tasks-dashboard-project-A0000000-0000-0000-0000-000000000001"].firstMatch
        let beta = app.descendants(matching: .any)["tasks-dashboard-project-B0000000-0000-0000-0000-000000000002"].firstMatch
        XCTAssertTrue(alpha.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(beta.exists)
        let wide = app.descendants(matching: .any)["tasks-ipad-overview"].firstMatch.exists
        let alphaFirst = wide ? alpha.frame.minX < beta.frame.minX : alpha.frame.minY < beta.frame.minY
        let first = alphaFirst ? alpha : beta
        let second = alphaFirst ? beta : alpha
        // Move upward on iPhone so the drop stays inside the section as rows shift.
        let source = (wide ? first : second).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let destination = (wide ? second : first).coordinate(withNormalizedOffset: CGVector(dx: wide ? 0.95 : 0.5, dy: wide ? 0.5 : 0.05))
        source.press(forDuration: 1.2, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 2)
        // The status overlay can expire while XCTest waits for the drag to settle.
        // Verify the resulting order, then verify it again from persisted state.
        let reordered = NSPredicate { _, _ in
            guard first.exists, second.exists else { return false }
            return wide ? first.frame.minX > second.frame.minX : first.frame.minY > second.frame.minY
        }
        let moved = XCTNSPredicateExpectation(predicate: reordered, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 10), .completed,
                       "Dragging a project should swap the project order.")
        // This sheet reads the saved model rather than the List's drag preview.
        controls.tap()
        let firstControl = app.buttons[alphaFirst ? "Hide Alpha Project" : "Hide Beta Project"]
        let secondControl = app.buttons[alphaFirst ? "Hide Beta Project" : "Hide Alpha Project"]
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            firstControl.exists && secondControl.exists && firstControl.frame.minY > secondControl.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed,
                       "The project controls should reflect the saved order after dragging.")
        app.buttons["Done"].tap()
        app.terminate()
        app.launch()
        let persisted = XCTNSPredicateExpectation(predicate: reordered, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [persisted], timeout: 15), .completed,
                       "The reordered projects should keep their order after relaunching.")

        controls.tap()
        app.buttons["Hide Alpha Project"].tap()
        app.buttons["Hide Beta Project"].tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["All Project Cards Hidden"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["All Project Cards Hidden"].waitForExistence(timeout: 15))
        controls.tap()
        app.buttons["Show Alpha Project"].tap()
        app.buttons["Show Beta Project"].tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(alpha.waitForExistence(timeout: 5))
        XCTAssertTrue(beta.exists)
        alpha.tap()
        XCTAssertTrue(app.buttons["task-board-add"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testCIAndReleaseProjectNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-feature-navigation"]
        app.launch()
        app.buttons["Projects"].firstMatch.tap()
        let project = app.buttons["flowcy-project-project"]
        XCTAssertTrue(project.waitForExistence(timeout: 15))
        project.tap()
        XCTAssertTrue(app.scrollViews["flowcy-project-overview"].waitForExistence(timeout: 10))

        selectFeature("Dependency & CI Updates", in: app)
        let history = app.buttons.matching(NSPredicate(format: "label CONTAINS 'CI History'")).firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts["Could Not Complete Request"].exists)
        history.tap()
        XCTAssertTrue(app.navigationBars["CI History"].waitForExistence(timeout: 5))
        app.navigationBars["CI History"].buttons.element(boundBy: 0).tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Dependencies & Security'")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Scans Unavailable"].waitForExistence(timeout: 5))
        app.navigationBars["Dependencies & Security"].buttons.element(boundBy: 0).tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Automation'")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Automation Unavailable"].waitForExistence(timeout: 5))
        app.navigationBars["Automation"].buttons.element(boundBy: 0).tap()

        selectFeature("Releases", in: app)
        let workflow = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Publish App'")).firstMatch
        XCTAssertTrue(workflow.waitForExistence(timeout: 10))
        workflow.tap()
        XCTAssertTrue(app.navigationBars["release.yml"].waitForExistence(timeout: 5))
        app.buttons["Release"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["release.yml"].waitForExistence(timeout: 5))
        capture("Project CI and Release Navigation")
    }

    @MainActor
    private func selectFeature(_ title: String, in app: XCUIApplication) {
        let item = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        if !item.isHittable {
            // Compact iPhone navigation returns to the feature list; wide layouts retain it.
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    @MainActor
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIApplication().screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
