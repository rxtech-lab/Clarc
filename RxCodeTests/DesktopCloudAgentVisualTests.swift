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
                         senderName: "You", text: "@Researcher how did the build go?", createdAt: "2026-12-12T09:00:00Z"),
            CloudMessage(id: "a", conversationId: group.id, seq: 2, senderType: "agent", senderId: "research",
                         senderName: "Researcher", text: "The build passed. The preview is ready.", createdAt: "2026-12-12T09:01:00Z")
        ], lastReceivedSeq: 2, in: group.id)
        let context = DesktopCloudConversationContext(
            conversation: group, contacts: directory.contacts, directory: directory, api: api,
            groupActions: .init(rename: {}, editMembers: {}, delete: {}),
            onRefreshDirectory: {}, onRevoke: {}, onBack: {}
        )
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        appState.cloudProjects = [.init(id: "workspace", name: "Cloud Workspace")]
        let content = DesktopCloudConversationView(sidebarVisible: .constant(true), context: context)
            .environment(appState)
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
        let groupEditorFrame = editor.convert(editor.bounds, to: host.view)
        let groupTrailingInset = host.view.bounds.maxX - groupEditorFrame.maxX
        editor.insertText("Review this ", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(180))
        try attachScreenshot(of: host.view, named: "Mac Group Composer")
        editor.insertText("@", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(window.attachedSheet)
        try attachScreenshot(of: host.view, named: "Mac Group Suggestions")
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await Task.sleep(for: .milliseconds(100))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(editor.string, "Review this @Editor ")
        editor.insertText("@res", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(150))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(editor.string, "Review this @Editor @Researcher ")
        editor.insertText("@cloud", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(350))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(editor.string, "Review this @Editor @Researcher @Cloud Workspace ")
        XCTAssertEqual(editor.selectedRange().location, editor.string.utf16.count)
        try await Task.sleep(for: .milliseconds(200))
        try attachScreenshot(of: host.view, named: "Mac Group Chips")

        let contact = try XCTUnwrap(directory.contacts.first)
        let direct = try XCTUnwrap(directory.existingDirectConversation(for: contact))
        directory.mergeMessages([
            CloudMessage(id: "direct-question", conversationId: direct.id, seq: 1, senderType: "user", senderId: "owner",
                         senderName: "You", text: "@researcher is the preview ready?", createdAt: "2026-12-12T09:00:00Z"),
            CloudMessage(id: "direct-answer", conversationId: direct.id, seq: 2, senderType: "agent", senderId: "research",
                         senderName: "Researcher", text: "Yes, the preview is ready.", createdAt: "2026-12-12T09:01:00Z",
                         metadata: ["explicitReply": .bool(true), "replyQuote": .string("@researcher is the preview ready?")])
        ], lastReceivedSeq: 2, in: direct.id)
        let directContext = DesktopCloudConversationContext(
            conversation: direct, contacts: directory.contacts, directory: directory, api: api,
            groupActions: .init(rename: {}, editMembers: {}, delete: {}),
            onRefreshDirectory: {}, onRevoke: {}, onBack: {}
        )
        let chat = DesktopCloudConversationView(sidebarVisible: .constant(true), context: directContext)
            .environment(appState)
            .environment(WindowState())
            .frame(width: 1150, height: 560)
            .background(ClaudeTheme.background)
        let directHost = NSHostingController(rootView: chat)
        window.contentViewController = directHost
        window.setContentSize(directHost.view.fittingSize)
        try await Task.sleep(for: .milliseconds(350))
        try attachScreenshot(of: directHost.view, named: "Mac Direct Chat")
        let directEditor = try XCTUnwrap(findEditor(directHost.view))
        let directEditorFrame = directEditor.convert(directEditor.bounds, to: directHost.view)
        XCTAssertEqual(directEditorFrame.minX, groupEditorFrame.minX, accuracy: 1)
        XCTAssertEqual(directHost.view.bounds.maxX - directEditorFrame.maxX, groupTrailingInset, accuracy: 1)
        for token in ["@res", "@cl"] {
            directEditor.insertText(token, replacementRange: directEditor.selectedRange())
            try await Task.sleep(for: .milliseconds(350))
            directEditor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        }
        XCTAssertEqual(directEditor.string, "@researcher @Cloud Workspace ")
        try await Task.sleep(for: .milliseconds(200))
        try attachScreenshot(of: directHost.view, named: "Mac Direct Chips")

        try await checkAgentSheet("Cloud Events") {
            AgentEventsSheet(agent: contact, api: api).frame(width: 600, height: 620)
        }
    }

    func testLocalAgentMailboxSheet() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for empty in [true, false] {
            let host = empty ? "empty-inbox.example" : "settings-fixture.example"
            let api = CloudAgentClient(baseURL: URL(string: "https://\(host)")!, session: session) { _ in "fixture" }
            try await checkAgentSheet(empty ? "Local Agent Email Empty" : "Local Agent Email") {
                NavigationStack {
                    LocalAgentMailboxView(id: UUID(), name: empty ? "Bello" : "Editor", api: api)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") {} }
                        }
                }
                .frame(width: 560, height: 580)
                .preferredColorScheme(.dark)
            }
        }
    }

    func testGroupRenameSheet() async throws {
        try await checkAgentSheet("macOS Rename Group", minimumSize: NSSize(width: 420, height: 300)) {
            CloudGroupRenameSheet(name: "Release Group") { _ in }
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
            onSelectCloud: { _ in }, cloudAgent: { contact, api in contact.managedAgent(api: api) },
            onRetryAvatar: { _ in }, onSelectGroup: { _ in }, localAgent: { $0.managedAgent() },
            groupActions: { _ in .init(rename: {}, editMembers: {}, delete: {}) }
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
        let local = try XCTUnwrap(state.agentProfiles.first)
        let selectedConversationID = try XCTUnwrap(directory.existingDirectConversation(for: contact)?.id)
        edits.page = .cloudConversation(selectedConversationID)
        let content = HStack(spacing: 0) {
            AgentHubSidebar(
                page: Bindable(edits).page,
                onNew: {},
                onNewCloud: {},
                onNewCloudGroup: {},
                onGroup: { _ in },
                localAgent: { profile in profile.editableAgent { edits.local = profile } },
                onRemoteAccess: {},
                cloud: directory,
                onSelectCloud: { selected in
                    XCTAssertEqual(selected.id, contact.id)
                    edits.page = .cloudConversation(selectedConversationID)
                },
                cloudAgent: { contact, api in contact.editableAgent(api: api) { edits.cloud = contact } },
                onRetryAvatar: { _ in },
                groupActions: { _ in .init(rename: {}, editMembers: {}, delete: {}) }
            )
            .frame(width: 272)
            Rectangle().fill(ClaudeTheme.divider).frame(width: 1)
            DesktopAgentTestHeader(selection: edits, local: local, contact: contact, api: api)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(ClaudeTheme.background)
        }
        .sheet(item: Bindable(edits).local) { AgentProfileEditor(profile: $0) }
        .sheet(item: Bindable(edits).cloud) { CloudAgentProfileEditor(agent: $0, api: api, onSaved: {}) }
        .environment(state)
        .frame(width: 760, height: 560)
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
        func element(_ identifier: String) -> AnyObject? {
            var nodes: [AnyObject] = [window, host.view]
            var visited = Set<ObjectIdentifier>()
            while let node = nodes.popLast() {
                guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityIdentifier?() == identifier { return node }
                nodes.append(contentsOf: (node.accessibilityChildren?() ?? []).map { $0 as AnyObject })
                if let view = node as? NSView { nodes.append(contentsOf: view.subviews) }
            }
            return nil
        }

        let cases: [(String, String, AgentHubPage)] = [
            (local.id.uuidString, "agent-profile-\(local.displayName)", .agent(local.id)),
            (contact.id, "cloud-agent-profile-\(contact.name)", .cloudConversation(selectedConversationID))
        ]
        for (id, identifier, page) in cases {
            let avatarID = "agent-edit-avatar-\(id)"
            XCTAssertNil(element(avatarID), "An unselected agent should have no edit avatar in the sidebar")
            let row = try XCTUnwrap(element(identifier))
            let rowFrame = try XCTUnwrap(row.accessibilityFrame?())
            // The avatar is centered 33 points from the sidebar's leading edge.
            let avatarCenter = window.convertPoint(toScreen: host.view.convert(CGPoint(x: 33, y: 0), to: nil))
            XCTAssertTrue(rowFrame.contains(CGPoint(x: avatarCenter.x, y: rowFrame.midY)))
            XCTAssertEqual(row.accessibilityPerformPress?(), true)
            XCTAssertEqual(edits.page, page)
            XCTAssertNil(edits.local)
            XCTAssertNil(edits.cloud)
            let headerDeadline = ContinuousClock.now + .seconds(3)
            while element(avatarID) == nil, ContinuousClock.now < headerDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let button = try XCTUnwrap(element(avatarID), "Missing main header avatar for \(id)")
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            let deadline = ContinuousClock.now + .seconds(5)
            while window.attachedSheet == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(edits.cloud?.id ?? edits.local?.id.uuidString, id)
            let sheet = try XCTUnwrap(window.attachedSheet)
            try await Task.sleep(for: .milliseconds(450))
            let view = try XCTUnwrap(sheet.contentView)
            let name = id == contact.id ? "Cloud" : "Local"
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
        let reviewAPI = CloudAgentClient(baseURL: URL(string: "https://review-fixture.example")!, session: session) { _ in "fixture" }
        let views = [
            ("Review Avatar Design", AnyView(AgentAvatarStudio(cloud: agent, api: reviewAPI, onUpdated: {}))),
            ("Cloud Avatar Studio", AnyView(AgentAvatarStudio(cloud: agent, api: api, onUpdated: {}))),
            ("Local Avatar Studio", AnyView(AgentAvatarStudio(local: profile, session: PetLookCreationSession(base: look), save: { _ in })))
        ]
        for (name, view) in views {
            let host = NSHostingController(rootView: view.environment(state).frame(width: 920, height: 640)
                .background(Color(nsColor: .windowBackgroundColor)))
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

    private func checkAgentSheet(_ name: String, minimumSize: NSSize = NSSize(width: 540, height: 560),
                                 @ViewBuilder sheet: () -> some View) async throws {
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
        try await checkSheet(in: window, presentation: presentation, named: name, minimumSize: minimumSize)
    }

    private func checkSheet(in window: NSWindow, presentation: DesktopCloudAgentSheetState, named name: String,
                            minimumSize: NSSize = NSSize(width: 540, height: 560)) async throws {
        presentation.isPresented = true
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let sheetContent = try XCTUnwrap(sheet.contentView)
        try await Task.sleep(for: .milliseconds(550))
        sheetContent.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.height, minimumSize.height)
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.width, minimumSize.width)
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

private struct DesktopAgentTestHeader: View {
    let selection: DesktopCloudAgentSheetState
    let local: AgentProfile
    let contact: CloudAgentContact
    let api: CloudAgentClient

    var body: some View {
        if selection.page == .agent(local.id) {
            DesktopAgentHeader(agent: local.editableAgent { selection.local = local }, sidebarVisible: .constant(true),
                               subtitle: nil, pose: .idle, tint: Color(hex: local.colorHex)) { DesktopLocalTag() }
        } else {
            DesktopAgentHeader(agent: contact.editableAgent(api: api) { selection.cloud = contact }, sidebarVisible: .constant(true),
                               subtitle: nil, pose: .idle, tint: ClaudeTheme.accent) { DesktopCloudTag() }
        }
    }
}

@MainActor @Observable
private final class DesktopCloudAgentSheetState {
    var page: AgentHubPage = .team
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
                 "directConversationId":"dm-research","flowcyToolsEnabled":true,
                 "mailbox":{"address":"researcher@agents.example","status":"active"}},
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
        } else if url.path.hasSuffix("/mcp-marketplace") {
            status = 200
            data = Data("""
                {"items":[
                  {"id":"documents","slug":"documents","title":"Documents","publisher":"Workspace","transport":"http","authType":"oauth",
                   "description":"Search shared documents, read pages and list folders."},
                  {"id":"tracker","slug":"tracker","title":"Issue tracker","transport":"http","authType":"api_key"},
                  {"id":"notes","slug":"notes","title":"Notion","category":"Productivity","transport":"http","authType":"oauth"},
                  {"id":"design","slug":"design","title":"Figma","category":"Design","transport":"http","authType":"oauth"},
                  {"id":"code","slug":"code","title":"GitHub","category":"Developer Tools","transport":"http","authType":"bearer"}]}
                """.utf8)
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
        } else if url.host == "empty-inbox.example", url.path.contains("/local-agents/") {
            status = 200
            data = Data("""
                {"domain":"assistant.example","mailbox":{"agentId":"bello","id":"bello-inbox","localPart":"bello",
                 "domain":"assistant.example","address":"bello@assistant.example","status":"active"}}
                """.utf8)
        } else if url.path.hasSuffix("/bello/emails") {
            status = 200
            data = Data(#"{"emails":[]}"#.utf8)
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
        } else if url.host == "review-fixture.example", url.path.hasSuffix("/avatar/status") {
            status = 200
            data = Data("""
                {"agent":{"id":"research","name":"Researcher","slug":"researcher","instructions":"",
                "status":"active","tag":"Cloud","initials":"RE","avatarStatus":"ready"},
                "history":[{"id":"design","status":"succeeded","stage":"ready","title":"Avatar design","isCurrent":false,
                "designPlan":["idle","working","thinking","wave","custom-guitar"],"storageKey":"preview",
                "prompt":"A friendly research assistant with a blue scarf."}]}
                """.utf8)
        } else if url.path.hasSuffix("/avatar/status") {
            status = 200
            let run = #"{"id":"job","status":"pending","stage":"generating","title":"Generating four poses","isCurrent":false,"poses":["idle","working","thinking","wave"],"livePoses":{"idle":{"sheetUrl":"/avatar?key=sample","columns":1,"rows":1,"frameCount":1,"frameDurationMs":180}},"prompt":"A friendly research assistant with a blue scarf."}"#
            data = Data("""
                {"agent":{"id":"research","name":"Researcher","slug":"researcher","instructions":"Research the release.",
                "status":"active","tag":"Cloud","initials":"RE","avatarStatus":"generating"},
                "activeGeneration":\(run),"history":[\(run)],
                "stickerPack":{"poses":{"idle":{"sheetUrl":"/avatar?key=sample","columns":1,"rows":1,
                "frameCount":1,"frameDurationMs":180}}}}
                """.utf8)
        } else if url.path.hasSuffix("/avatar") {
            status = 200
            if let frame = PetLookThumbnail.frames(PetCharacter.preset("cat"), animated: false)?.first,
               let png = NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]) {
                data = png
            } else {
                data = Self.makeFixtureAvatarPNG()
            }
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
