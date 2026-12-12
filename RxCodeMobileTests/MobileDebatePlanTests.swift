import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileDebatePlanTests: XCTestCase {
    func testPlanShowsOnlyTheSelectedVersionsWalkthrough() async throws {
        let draft = DebatePlanVersion(id: UUID(), title: "Planner draft", markdown: "Save a backup.")
        let final = DebatePlanVersion(id: UUID(), title: "Host plan", markdown: """
        ## Recover settings after a failed import

        Save a local copy before importing settings. If an import fails, restore the previous settings automatically.

        ### Verification

        Import a damaged file and confirm that the previous settings are still available.
        """)
        let card = ToolCall(id: "walkthrough", name: "ide__show_ui", input: [
            "title": "How settings recovery works",
            "spec": ["root": "tabs", "elements": [
                "tabs": ["type": "Tabs", "props": ["tabs": ["Flow", "Checks"]], "children": ["flow", "checks"]],
                "flow": ["type": "Steps", "props": ["items": [
                    ["title": "Save a copy", "detail": "Keep the current settings on this device."],
                    ["title": "Validate the import"], ["title": "Restore on failure"]
                ]]],
                "checks": ["type": "Text", "props": ["text": "Try a damaged file."]]
            ]]
        ])
        let messages = [DebateMessage(id: UUID(), speaker: "Host", model: "Host", text: final.markdown,
                                      versionID: final.id, tools: [card])]
        typealias Page = MobileDebatePlanView.Page
        let versions = [draft, final]
        let snapshot = DebateSnapshot(goal: "Plan imports", revision: UUID(), messages: nil, speaker: "Host",
                                      liveText: "", error: nil, approved: false, liveTools: [card], liveWritesPlan: true)
        let pinned = Page.resolve(selectedID: draft.id, snapshot: snapshot, versions: versions, messages: messages)
        XCTAssertEqual(pinned, .version(draft, number: 1, []))
        let live = Page.resolve(selectedID: nil, snapshot: snapshot, versions: versions, messages: messages)
        guard case let .live(_, cards) = live else { return XCTFail("Expected the live walkthrough") }
        XCTAssertEqual(cards.map(\.id), [card.id])
        let page = Page.resolve(selectedID: nil, snapshot: nil, versions: versions, messages: messages)
        XCTAssertEqual(page, .version(final, number: 2, cards))

        let view = MobileDebatePlanView(sessionID: "fixture", page: page, canComment: true) { _, _, _ in }
            .environmentObject(MobileAppState())
        let host = UIHostingController(rootView: view)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(400))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Implementation Plan"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
