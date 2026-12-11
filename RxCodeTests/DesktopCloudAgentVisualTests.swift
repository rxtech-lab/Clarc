import AppKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class DesktopCloudAgentVisualTests: XCTestCase {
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

        presentation.isPresented = true
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let sheetContent = try XCTUnwrap(sheet.contentView)
        sheetContent.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.height, 560)
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.width, 540)
        try await Task.sleep(for: .milliseconds(350))
        try attachScreenshot(of: sheetContent.superview ?? sheetContent, named: "macOS New Cloud Agent")
    }

    func testUnifiedSidebarShowsLocalAndCloudAgentsWithAvatarsAndChips() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://cloud-agent-fixture.example")!, session: session) { _ in "fixture" }
        let directory = DesktopCloudAgentDirectory()
        directory.setAccount("fixture-account", api: api)
        await directory.refresh()
        XCTAssertNil(directory.error)
        XCTAssertNotNil(directory.existingDirectConversation(for: try XCTUnwrap(directory.contacts.first)))

        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.agentProfiles = [
            AgentProfile(
                name: "Bello",
                petLookId: PetLook.builtins.first?.id,
                instructions: "Should tapback my message if needed."
            ),
        ]
        let selectedConversationID = try XCTUnwrap(directory.directConversations.first?.id)
        let content = HStack(spacing: 0) {
            AgentHubSidebar(
                page: .constant(.cloudConversation(selectedConversationID)),
                onNew: {},
                onNewCloud: {},
                onEdit: { _ in },
                onDelete: { _ in },
                onRemoteAccess: {},
                cloud: directory,
                onSelectCloud: { _ in },
                onEditCloud: { _ in },
                onRetryAvatar: { _ in }
            )
            .frame(width: 272)
            Rectangle().fill(ClaudeTheme.divider).frame(width: 1)
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeTheme.background)
        }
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
                 "directConversationId":"dm-research"},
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
