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
        let profile = AgentProfile(name: "Planner", petLookId: "dog-buddy")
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
        app.buttons["agent-actions-menu"].tap()
        app.buttons["agent-editAgent"].tap()
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitForExistence(timeout: 5))
        capture("Planner Agent Editor")
        let address = app.descendants(matching: .any)["agent-editor-email"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        XCTAssertEqual(address.value as? String, "planner@agents.example")
        openAvatarStudio(in: app, name: "Local Avatar Studio")
        let prompt = app.descendants(matching: .any)["avatar-prompt"].firstMatch
        prompt.tap()
        prompt.typeText("Blue scarf")
        if app.buttons["Done"].firstMatch.exists { app.buttons["Done"].firstMatch.tap() }
        app.swipeUp()
        app.swipeUp()
        app.buttons["avatar-generate"].tap()
        let approve = app.buttons["avatar-approve"]
        XCTAssertTrue(approve.waitForExistence(timeout: 10))
        approve.tap()
        let save = app.buttons["Save & Use"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitForExistence(timeout: 5))
        let avatarPicker = app.descendants(matching: .any)["agent-avatar-picker"].firstMatch
        XCTAssertTrue(avatarPicker.waitForExistence(timeout: 5))
        XCTAssertEqual(avatarPicker.value as? String, "Studio Draft")
        app.buttons["Cancel"].firstMatch.tap()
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
        XCTAssertEqual(app.buttons["agent-actions-menu"].value as? String, "Nova")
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
        XCTAssertEqual(actions.label, "Agent settings")
        XCTAssertLessThan(app.buttons["assistant-picker"].frame.maxX, actions.frame.midX)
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
        let address = app.descendants(matching: .any)["agent-editor-email"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        XCTAssertEqual(address.value as? String, "nova@assistant.rxlab.app")
        openAvatarStudio(in: app, name: "Cloud Avatar Studio")
        app.buttons["avatar-refine"].tap()
        XCTAssertTrue(app.buttons["Overall design"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Wave only"].exists)
        capture("Refine Pose")
        app.buttons["Cancel"].firstMatch.tap()
        app.swipeUp()
        app.buttons["Add Pose"].tap()
        XCTAssertTrue(app.navigationBars["Add Pose"].waitForExistence(timeout: 5))
        capture("Add Pose")
        app.buttons["Cancel"].firstMatch.tap()
        app.buttons["avatar-generate"].tap()
        let approve = app.buttons["avatar-approve"]
        XCTAssertTrue(approve.waitForExistence(timeout: 10))
        capture("Review Avatar Design")
        approve.tap()
        XCTAssertTrue(app.buttons["avatar-pose-wave"].waitForExistence(timeout: 10))
        app.swipeUp()
        app.buttons["Generation History"].tap()
        XCTAssertTrue(app.staticTexts["Core poses"].waitForExistence(timeout: 5))
        app.buttons["Restore…"].tap()
        let confirm = app.buttons["Restore Avatar"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Core poses"].waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func openAvatarStudio(in app: XCUIApplication, name: String) {
        app.buttons["agent-avatar-studio"].tap()
        XCTAssertTrue(app.navigationBars["Avatar Studio"].waitForExistence(timeout: 5))
        let wave = app.buttons["avatar-pose-wave"]
        XCTAssertTrue(wave.waitForExistence(timeout: 5))
        wave.tap()
        XCTAssertTrue(wave.isSelected)
        app.buttons["Flip"].tap()
        app.buttons["Pause"].tap()
        XCTAssertTrue(app.sliders["Animation frame"].waitForExistence(timeout: 5))
        capture(name)
        app.buttons["Play"].tap()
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
        XCTAssertEqual(app.buttons["agent-actions-menu"].value as? String, "Atlas")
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
        XCTAssertEqual(app.buttons["agent-actions-menu"].value as? String, "Atlas")
    }

    @MainActor
    func testCreateRenameAndDeleteCloudGroup() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let agent = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 15))
        agent.tap()
        let create = app.buttons["New Group Chat"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        create.tap()
        let name = app.textFields["Group name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Launch Team")
        let member = app.switches["new-cloud-group-agent-nova"].firstMatch
        let toggle = member.switches.firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        let createGroup = app.buttons["Create"]
        XCTAssertTrue(createGroup.isEnabled)
        createGroup.tap()

        let actions = app.buttons["flowcy-group-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        app.buttons["Rename Group…"].tap()
        let rename = app.textFields["cloud-group-rename-name"]
        let save = app.buttons["cloud-group-rename-save"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        XCTAssertEqual(rename.value as? String, "Launch Team")
        XCTAssertFalse(save.isEnabled)
        capture("iPhone Rename Group")
        rename.tap()
        rename.typeText(" Review")
        save.tap()
        XCTAssertTrue(app.navigationBars["Launch Team Review"].waitForExistence(timeout: 5))

        actions.tap()
        app.buttons["Delete Group…"].tap()
        let delete = app.buttons["Delete Group"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        capture("iPhone Delete Group Confirmation")
        delete.tap()
        XCTAssertTrue(app.buttons["flowcy-cloud-group-cloud-group-studio"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["flowcy-cloud-group-cloud-group-created"].exists)
    }

    @MainActor
    func testAgentChatRestoresAfterRelaunchAndBackClearsSelection() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let arguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launchArguments = arguments
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        let direct = app.buttons["cloud-agent-nova"]
        let composer = app.textViews["flowcy-agent-composer"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(direct.waitForExistence(timeout: 10))
        direct.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        app.terminate()
        app.launchArguments = arguments + ["-uitest-restore-agent-chat"]
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["agent-actions-menu"].waitForExistence(timeout: 5))
        capture("Restored Nova Chat")

        app.buttons["assistant-picker"].tap()
        XCTAssertTrue(direct.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(direct.waitForExistence(timeout: 5))
        XCTAssertFalse(composer.exists)
    }

    @MainActor
    func testAgentRestoresGroupChatAndFallsBackWhenGroupIsGone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let arguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launchArguments = arguments
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        let group = app.buttons["flowcy-cloud-group-cloud-group-studio"]
        let title = app.navigationBars["Studio Planning"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        group.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))

        app.terminate()
        app.launchArguments = arguments + ["-uitest-restore-agent-chat"]
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        capture("Restored Studio Planning Chat")

        app.terminate()
        app.launchArguments += ["-uitest-hide-cloud-groups"]
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.buttons["cloud-agent-nova"].waitForExistence(timeout: 10))
        XCTAssertTrue(group.waitForNonExistence(timeout: 10))
        XCTAssertFalse(title.exists)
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
        XCTAssertFalse(app.navigationBars["Mention Agent"].exists)
        XCTAssertTrue(composer.isHittable)
        capture("Group Agent Suggestions")
        nova.tap()
        XCTAssertTrue(app.buttons["flowcy-agent-send"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova ")
        XCTAssertFalse(app.buttons["Mention Agent"].exists)
        composer.typeText("@sa")
        XCTAssertTrue(nova.waitForNonExistence(timeout: 5))
        let sage = app.buttons["Sage"]
        XCTAssertTrue(sage.waitForExistence(timeout: 5))
        sage.tap()
        XCTAssertTrue(sage.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova @sage ")
        composer.typeText("@cl")
        let project = app.buttons["mention-project:quick-search-project"]
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        capture("Group Project Suggestions")
        project.tap()
        XCTAssertTrue(project.waitForNonExistence(timeout: 5))
        composer.typeText("review")
        XCTAssertEqual(composer.value as? String, "@nova @sage @Cloud Workspace review")
        capture("Group Mention Chips")

        app.terminate()
        app.launch()
        XCTAssertTrue(agent.waitForExistence(timeout: 15))
        agent.tap()
        let direct = app.buttons["cloud-agent-nova"]
        XCTAssertTrue(direct.waitForExistence(timeout: 10))
        direct.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("@")
        let member = app.buttons["mention-agent:nova"]
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["mention-agent:sage"].exists)
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        capture("Direct Mention Suggestions")
        member.tap()
        composer.typeText("@cl")
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        project.tap()
        XCTAssertTrue(project.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova @Cloud Workspace ")
        capture("Direct Mention Chips")
        composer.typeText("status?")
        app.buttons["flowcy-agent-send"].tap()
        let sent = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "@nova @Cloud Workspace status?")
        ).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        capture("Direct Sent Mention Chips")
    }

    @MainActor
    func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIApplication().screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
