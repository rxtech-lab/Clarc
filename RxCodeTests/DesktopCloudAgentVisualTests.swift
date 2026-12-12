import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class DesktopCloudAgentVisualTests: XCTestCase {
    func testSharedAgentComposerAndLocalMailbox() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://settings-fixture.example")!, session: session) { _ in "fixture" }
        let directory = DesktopCloudAgentDirectory()
        directory.setAccount("group-fixture", api: api)
        await directory.refresh()
        let group = try XCTUnwrap(directory.groups.first)
        directory.mergeMessages([
            CloudMessage(id: "q", conversationId: group.id, seq: 1, senderType: "user", senderId: "owner",
                         senderName: "You", text: "How did the build go?", createdAt: "2026-12-12T09:00:00Z"),
            CloudMessage(id: "a", conversationId: group.id, seq: 2, senderType: "agent", senderId: "research",
                         senderName: "Researcher", text: "The build passed. The preview is ready.", createdAt: "2026-12-12T09:01:00Z")
        ], lastReceivedSeq: 2, in: group.id)
        let context = DesktopCloudConversationContext(
            conversation: group, contacts: directory.contacts, directory: directory, api: api,
            onUpdate: { _ in }, onRefreshDirectory: {}, onRevoke: {}, onBack: {}
        )
        let content = DesktopCloudConversationView(sidebarVisible: .constant(true), context: context)
            .environment(AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false))
            .environment(WindowState())
            .frame(width: 800, height: 560)
            .background(ClaudeTheme.background)
        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))
        func findEditor(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            for child in view.subviews {
                if let match = findEditor(child) { return match }
            }
            return nil
        }
        let editor = try XCTUnwrap(findEditor(host.view))
        editor.insertText("Review this ", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(180))
        try attachScreenshot(of: host.view, named: "Mac Group Composer")
        editor.insertText("@", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(600))
        let sheet = try XCTUnwrap(window.attachedSheet)
        let view = try XCTUnwrap(sheet.contentView)
        try attachScreenshot(of: view.superview ?? view, named: "Mac Group Suggestions")
        window.endSheet(sheet)

        let contact = try XCTUnwrap(directory.contacts.first)
        try await checkAgentSheet("Cloud Events") {
            AgentEventsSheet(agent: contact, api: api).frame(width: 600, height: 620)
        }
        try await checkAgentSheet("Local Agent Email") {
            NavigationStack {
                LocalAgentMailboxView(id: UUID(), name: "Planner", api: api)
            }.frame(width: 560, height: 580)
        }
    }

    func testTeamShowsCloudContactsAndNewAgentUsesAFullHeightSheet() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://cloud-agent-fixture.example")!, session: session) { _ in "fixture" }
        let directory = DesktopCloudAgentDirectory()
        directory.setAccount("fixture-account", api: api)
        await directory.refresh()
        XCTAssertNil(directory.error)
        XCTAssertEqual(directory.contacts.map(\.name), ["Researcher", "Editor"])
        XCTAssertEqual(directory.groups.map(\.desktopDisplayName), ["Release Group"])

        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.agentProfiles = [AgentProfile(name: "Workspace Planner", instructions: "Plans local workspace tasks.")]
        let presentation = DesktopCloudAgentSheetState()
        let content = AgentTeamOverview(
            sidebarVisible: .constant(true), onSelect: { _ in }, onNew: {},
            cloud: directory, onNewCloud: { presentation.isPresented = true }, onNewGroup: {}, onSignIn: {},
            onSelectCloud: { _ in }, onEditCloud: { _ in }, onRetryAvatar: { _ in }, onSelectGroup: { _ in }
        )
        .environment(state)
        .environment(WindowState())
        .frame(width: 1080, height: 760)
        .background(ClaudeTheme.background)
        .sheet(isPresented: Bindable(presentation).isPresented) {
            CloudAgentProfileEditor(agent: nil, api: api, onSaved: {})
        }
        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await Task.sleep(for: .milliseconds(150))
        try attachScreenshot(of: host.view, named: "macOS Cloud Agents Team")

        try await checkSheet(in: window, presentation: presentation, named: "macOS New Cloud Agent")
    }

    func testUnifiedSidebarShowsLocalAndCloudAgentsWithAvatarsAndChips() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://cloud-agent-fixture.example")!,
                                   session: session, accountID: "fixture-account") { _ in "fixture" }
        let directory = DesktopCloudAgentDirectory()
        directory.setAccount("fixture-account", api: api)
        await directory.refresh()
        XCTAssertNil(directory.error)
        let contact = try XCTUnwrap(directory.contacts.first)
        XCTAssertNotNil(directory.existingDirectConversation(for: contact))
        // The directory can omit userId. Idle and working still use the same account-scoped portrait.
        let avatar = contact.managedAgent(api: api).avatar
        XCTAssertEqual(avatar.cacheKey.account, "fixture-account")
        guard case .portrait(let idle) = try await avatar.asset(for: .idle),
              case .portrait(let working) = try await contact.managedAgent(api: api).avatar.asset(for: .working) else {
            return XCTFail("Missing cloud portrait")
        }
        XCTAssertTrue(idle === working)

        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.agentProfiles = [
            AgentProfile(
                name: "Bello",
                petLookId: PetLook.builtins.first?.id,
                instructions: "Should tapback my message if needed."
            ),
        ]
        let edits = DesktopCloudAgentSheetState()
        let selectedConversationID = try XCTUnwrap(directory.directConversations.first?.id)
        let content = HStack(spacing: 0) {
            AgentHubSidebar(
                page: .constant(.cloudConversation(selectedConversationID)),
                onNew: {},
                onNewCloud: {},
                onGroup: { _ in },
                onEdit: { edits.local = $0 },
                onDelete: { _ in },
                onRemoteAccess: {},
                cloud: directory,
                onSelectCloud: { _ in XCTFail("Avatar opened chat") },
                onEditCloud: { edits.cloud = $0 },
                onRetryAvatar: { _ in }
            )
            .frame(width: 272)
            Rectangle().fill(ClaudeTheme.divider).frame(width: 1)
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeTheme.background)
        }
        .sheet(item: Bindable(edits).local) { AgentProfileEditor(profile: $0) }
        .sheet(item: Bindable(edits).cloud) { CloudAgentProfileEditor(agent: $0, api: api, onSaved: {}) }
        .environment(state)
        .frame(width: 420, height: 560)
        .preferredColorScheme(.dark)

        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        try attachScreenshot(of: host.view, named: "macOS Unified Agents Sidebar")
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        let localID = try XCTUnwrap(state.agentProfiles.first?.id)
        for id in [localID.uuidString, "research"] {
            var nodes: [AnyObject] = [window, host.view]
            var visited = Set<ObjectIdentifier>()
            var avatar: AnyObject?
            while let node = nodes.popLast() {
                guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityIdentifier?() == "agent-edit-avatar-\(id)" {
                    avatar = node
                    break
                }
                nodes.append(contentsOf: (node.accessibilityChildren?() ?? []).map { $0 as AnyObject })
                if let view = node as? NSView { nodes.append(contentsOf: view.subviews) }
            }
            let button = try XCTUnwrap(avatar, "Missing avatar for \(id)")
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            let deadline = ContinuousClock.now + .seconds(5)
            while window.attachedSheet == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(edits.cloud?.id ?? edits.local?.id.uuidString, id)
            let sheet = try XCTUnwrap(window.attachedSheet)
            try await Task.sleep(for: .milliseconds(450))
            let view = try XCTUnwrap(sheet.contentView)
            let name = id == "research" ? "Cloud" : "Local"
            try attachScreenshot(of: view.superview ?? view, named: "macOS Edit \(name) Agent")
            edits.local = nil
            edits.cloud = nil
            while window.attachedSheet != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func testSetupAndStudioSheetsForBothAgentTypes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://studio-fixture.example")!, session: session) { _ in "fixture" }
        let directory = try await api.contacts()
        let agent = try XCTUnwrap(directory.contacts.first)
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let look = try XCTUnwrap(PetLook.builtins.first)
        let profile = AgentProfile(name: "Planner", petLookId: look.id, instructions: "Plan work.")
        try await checkAgentSheet("Agent Setup") {
            CloudAgentSetupView(agent: agent, api: api, onUpdated: {}).environment(state)
        }
        let views = [
            ("Cloud Avatar Studio", AnyView(AgentAvatarStudio(cloud: agent, api: api, onUpdated: {}))),
            ("Local Avatar Studio", AnyView(AgentAvatarStudio(local: profile, session: PetLookCreationSession(base: look), save: { _ in })))
        ]
        for (name, view) in views {
            let host = NSHostingController(rootView: view.environment(state).frame(width: 920, height: 640))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(550))
            host.view.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(host.view.bounds.height, 560)
            try attachScreenshot(of: host.view, named: name)
        }
    }

    func testToolsAndMailboxSheets() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://settings-fixture.example")!, session: session) { _ in "fixture" }
        let directory = try await api.contacts()
        let researcher = try XCTUnwrap(directory.contacts.first)
        let editor = try XCTUnwrap(directory.contacts.last)
        try await checkAgentSheet("Agent Tools") {
            CloudAgentMCPView(agent: researcher, api: api)
        }
        try await checkAgentSheet("Agent Email Address") {
            CloudAgentMailboxView(agent: researcher, api: api, onUpdated: {})
        }
        try await checkAgentSheet("Agent Mailbox") {
            CloudAgentMailboxView(agent: editor, api: api, onUpdated: {})
        }
    }

    private func checkAgentSheet(_ name: String, @ViewBuilder sheet: () -> some View) async throws {
        let presentation = DesktopCloudAgentSheetState()
        let view = sheet()
        let content = Color.clear.frame(width: 1000, height: 800)
            .sheet(isPresented: Bindable(presentation).isPresented) { view }
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await checkSheet(in: window, presentation: presentation, named: name)
    }

    private func checkSheet(in window: NSWindow, presentation: DesktopCloudAgentSheetState, named name: String) async throws {
        presentation.isPresented = true
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let sheetContent = try XCTUnwrap(sheet.contentView)
        try await Task.sleep(for: .milliseconds(550))
        sheetContent.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.height, 560)
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.width, 540)
        try attachScreenshot(of: sheetContent.superview ?? sheetContent, named: name)
    }

    private func attachScreenshot(of view: NSView, named name: String) throws {
        let exportDir = ProcessInfo.processInfo.environment["RXCODE_EXPORT_CLOUD_AGENT_SCREENSHOT_DIR"]
        guard ProcessInfo.processInfo.environment["RXCODE_EXPORT_CLOUD_AGENT_SCREENSHOTS"] == "1" || exportDir != nil else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 6_000)
        if let exportDir {
            let folder = URL(fileURLWithPath: exportDir, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let filename = name.replacingOccurrences(of: " ", with: "-").lowercased() + ".png"
            try png.write(to: folder.appendingPathComponent(filename))
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

}

@MainActor @Observable
private final class DesktopCloudAgentSheetState {
    var local: AgentProfile?
    var cloud: CloudAgentContact?
    var isPresented = false
}

private nonisolated final class DesktopCloudAgentFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let data: Data
        if url.path.hasSuffix("/contacts") {
            status = 200
            let body = """
            {
              "contacts": [
                {"id":"research","name":"Researcher","slug":"researcher","bio":"Finds and summarizes source material.",
                 "instructions":"Research the release.","status":"active","tag":"Cloud","initials":"RE","avatarStatus":"ready",
                 "directConversationId":"dm-research","flowcyToolsEnabled":true},
                {"id":"edit","name":"Editor","slug":"editor","bio":"Reviews drafts for clarity and consistency.",
                 "instructions":"Edit the release notes.","status":"active","tag":"Cloud","initials":"ED","avatarStatus":"failed",
                 "avatarError":"Portrait generation failed."}
              ],
              "groups": [
                {"id":"release","kind":"group","title":"Release Group","lastSeq":0,"lastReadSeq":0,"maxExchangeTurns":6,
                 "members":[
                   {"memberType":"agent","memberId":"research","memberKey":"agent:research","role":"member","name":"Researcher"},
                   {"memberType":"agent","memberId":"edit","memberKey":"agent:edit","role":"member","name":"Editor"}
                 ],"createdAt":"2026-12-11T00:00:00Z","updatedAt":"2026-12-11T00:00:00Z"}
              ],
              "directConversations":[
                {"id":"dm-research","kind":"direct","title":null,"lastSeq":0,"lastReadSeq":0,"maxExchangeTurns":6,
                 "members":[
                   {"memberType":"agent","memberId":"research","memberKey":"agent:research","role":"member","name":"Researcher"}
                 ],"createdAt":"2026-12-11T00:00:00Z","updatedAt":"2026-12-11T00:00:00Z"}
              ]
            }
            """
            data = Data(body.utf8)
        } else if url.path.hasSuffix("/mcp-connections") {
            status = 200
            data = Data("""
                {"connections":[
                  {"id":"docs","marketplaceEntryId":"documents","label":"Team documents","status":"connected",
                   "discoveredTools":[{"name":"search"},{"name":"read"},{"name":"list"}]},
                  {"id":"issues","marketplaceEntryId":"tracker","label":"Issue tracker","status":"connected",
                   "discoveredTools":[{"name":"list"},{"name":"create"}]}]}
                """.utf8)
        } else if url.path.hasSuffix("/mcp-grants") {
            status = 200
            data = Data("""
                {"grants":[{"connection":{"id":"docs","label":"Team documents","status":"connected"},
                "entry":{"id":"documents","title":"Documents","slug":"documents"},
                "grant":{"id":"grant","connectionId":"docs","enabled":true}}]}
                """.utf8)
        } else if url.path.hasSuffix("/edit/mailbox") || url.path.contains("/local-agents/") {
            status = 200
            data = Data("""
                {"domain":"agents.example","mailbox":{"agentId":"edit","id":"editor-inbox","localPart":"editor",
                 "domain":"agents.example","address":"editor@agents.example","status":"active"}}
                """.utf8)
        } else if url.path.hasSuffix("/edit/emails") {
            status = 200
            data = Data("""
                {"emails":[
                  {"id":"reply","direction":"outbound","fromAddress":"editor@agents.example","toAddresses":["team@example.org"],
                   "subject":"Re: Release notes","status":"sent","createdAt":"2026-12-11T10:30:00Z"},
                  {"id":"draft","direction":"inbound","fromAddress":"team@example.org","toAddresses":["editor@agents.example"],
                   "subject":"Release notes","status":"received","createdAt":"2026-12-11T10:00:00Z"}]}
                """.utf8)
        } else if url.path.hasSuffix("/research/mailbox") {
            status = 200
            data = Data(#"{"domain":"agents.example","mailbox":null}"#.utf8)
        } else if url.path.hasSuffix("/research/emails") {
            status = 200
            data = Data(#"{"emails":[]}"#.utf8)
        } else if url.path.hasSuffix("/events") {
            status = 200
            data = Data("""
                {"settings":{"sources":["github_pull_request","webhook"],"autoReplyToEmail":false,
                 "intervalMinutes":15,"hasWebhookToken":true}}
                """.utf8)
        } else if url.path.hasSuffix("/setup") {
            status = 200
            data = Data("""
                {"steps":[
                {"id":"profile","title":"Role & instructions","description":"Tell Researcher what it's responsible for and how to work.",
                "state":"done","statusLabel":"Done","action":"View","destination":"profile"},
                {"id":"email","title":"Email address","description":"Give Researcher its own inbox so people and services can reach it.",
                "state":"todo","statusLabel":"To do","action":"Claim address","destination":"mailbox","canSkip":true},
                {"id":"tools","title":"Tools","description":"Manage built-in Flowcy tools and connected MCP servers.",
                "state":"done","statusLabel":"Done","action":"View","destination":"tools","optional":true},
                {"id":"portrait","title":"Portrait","description":"Create an animated avatar for Researcher.",
                "state":"waiting","statusLabel":"Generating…","action":"View","destination":"avatar","optional":true}],
                "summary":{"completed":2,"total":4,"remaining":1,"nextStepId":"email"}}
                """.utf8)
        } else if url.path.hasSuffix("/avatar/status") {
            status = 200
            let run = #"{"id":"job","status":"pending","stage":"generating","title":"Generating four poses","isCurrent":false,"prompt":"A friendly research assistant with a blue scarf."}"#
            data = Data("""
                {"agent":{"id":"research","name":"Researcher","slug":"researcher","instructions":"Research the release.",
                "status":"active","tag":"Cloud","initials":"RE","avatarStatus":"generating"},
                "activeGeneration":\(run),"history":[\(run)],
                "stickerPack":{"poses":{"idle":{"sheetUrl":"/avatar?key=sample","columns":1,"rows":1,
                "frameCount":1,"frameDurationMs":180}}}}
                """.utf8)
        } else if url.path.hasSuffix("/avatar") {
            status = 200
            data = Self.makeFixtureAvatarPNG()
        } else if url.path.hasSuffix("/models") {
            status = 200
            data = Data(#"{"models":[{"id":"openai/gpt-5","name":"GPT-5","provider":"OpenAI"}]}"#.utf8)
        } else {
            status = 404
            data = Data("{}".utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func makeFixtureAvatarPNG() -> Data {
        let size = 64
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            NSColor(calibratedRed: 0.25, green: 0.56, blue: 0.78, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: size, height: size).fill()
            NSColor(calibratedRed: 0.96, green: 0.85, blue: 0.72, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 16, y: 20, width: 32, height: 32)).fill()
            NSColor(calibratedRed: 0.18, green: 0.22, blue: 0.30, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 24, y: 36, width: 5, height: 5)).fill()
            NSBezierPath(ovalIn: NSRect(x: 35, y: 36, width: 5, height: 5)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }
}
