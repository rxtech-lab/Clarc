import Foundation
import XCTest
@testable import RxCodeCore

final class InspectorLayoutTests: XCTestCase {
    func testDefaultLayoutHasOnlyTheFixedChangesTab() throws {
        let layout = InspectorLayout()
        XCTAssertEqual(layout.tabs.allTabs.map(\.kind), [.changes])
        XCTAssertEqual(layout.selection, .changes)
    }

    func testChangesTabCannotBeClosed() throws {
        var layout = InspectorLayout()
        let changes = try XCTUnwrap(layout.tabs.selectedTab)
        layout.tabs.close(changes.id)
        XCTAssertEqual(layout.tabs.allTabs.map(\.kind), [.changes])
        XCTAssertFalse(InspectorTabKind.changes.isClosable)
    }

    func testRevealReusesSingletonsAndOpensTheRest() throws {
        var layout = InspectorLayout()
        let browser = layout.tabs.reveal(.browser)
        XCTAssertEqual(layout.tabs.reveal(.browser), browser)
        XCTAssertEqual(layout.tabs.open(.browser), browser)

        let terminal = layout.tabs.open(.tool(.terminal))
        let second = layout.tabs.open(.tool(.terminal))
        XCTAssertNotEqual(terminal, second)
        XCTAssertEqual(layout.selection, .tool(.terminal))
        XCTAssertEqual(layout.tabs.allTabs.map(\.kind), [.changes, .browser, .tool(.terminal), .tool(.terminal)])
    }

    func testNewTabsOpenAfterTheSelectedTab() throws {
        var layout = InspectorLayout()
        let changes = try XCTUnwrap(layout.tabs.selectedTab?.id)
        layout.tabs.open(.preview)
        layout.tabs.select(changes)
        layout.tabs.open(.launcher)
        XCTAssertEqual(layout.tabs.allTabs.map(\.kind), [.changes, .launcher, .preview])
        XCTAssertEqual(layout.selection, .launcher)
    }

    func testLauncherBecomesTheChosenTabOrRevealsAnOpenSingleton() throws {
        var layout = InspectorLayout()
        let launcher = layout.tabs.open(.launcher)
        XCTAssertEqual(layout.tabs.replace(launcher, with: .tool(.run)), launcher)
        XCTAssertEqual(layout.tabs.tab(launcher)?.kind, .tool(.run))

        let second = layout.tabs.open(.launcher)
        XCTAssertEqual(layout.tabs.replace(second, with: .tool(.run)), launcher)
        XCTAssertNil(layout.tabs.tab(second))
        XCTAssertEqual(layout.tabs.allTabs.map(\.kind), [.changes, .tool(.run)])
    }

    func testClosingATabSelectsTheTabBeforeIt() throws {
        var layout = InspectorLayout()
        layout.tabs.open(.preview)
        let browser = layout.tabs.open(.browser)
        layout.tabs.close(browser)
        XCTAssertEqual(layout.selection, .preview)
    }

    func testSavedThreadsStaySeparateFromSideChatsAndReuseTabsAcrossPanes() throws {
        var layout = InspectorLayout()
        let original = layout.tabs.focusedPaneID
        let saved = layout.tabs.open(.thread("a"))
        layout.tabs.split(saved, beside: original, edge: .below)
        let other = layout.tabs.open(.thread("b"), in: original)
        XCTAssertNotEqual(saved, other)
        XCTAssertEqual(layout.tabs.open(.thread("a"), in: original), saved)
        XCTAssertNotEqual(layout.tabs.focusedPaneID, original)

        let side = layout.tabs.revealSideChat(for: "a")
        XCTAssertNotEqual(saved, side)
        layout.tabs.selectVisibleTabs { $0.sideChat == nil }
        XCTAssertEqual(layout.tabs.selectedTab?.id, saved)
        layout.tabs.updateThreadID("resolved", for: saved)
        XCTAssertEqual(layout.tabs.open(.thread("resolved")), saved)
        XCTAssertEqual(InspectorLayout.restore(from: try JSONEncoder().encode(layout)), layout)
        layout.tabs.close(saved)
        XCTAssertNil(layout.tabs.tab(saved))
        XCTAssertEqual(layout.tabs.tab(other)?.kind, .thread("b"))
    }

    func testSideChatsBindToTheirThreadAndRecordTheirSession() throws {
        var layout = InspectorLayout()
        let first = layout.tabs.revealSideChat(for: "main-a")
        XCTAssertEqual(layout.tabs.revealSideChat(for: "main-a"), first)
        layout.tabs.setSideChatSession("side-1", for: first)
        XCTAssertEqual(layout.tabs.tab(first)?.kind.sideChat, InspectorSideChat(parentSessionID: "main-a", sessionID: "side-1"))

        let other = layout.tabs.revealSideChat(for: "main-b")
        XCTAssertNotEqual(other, first)
        layout.tabs.select(first)
        layout.tabs.selectVisibleTabs { $0.sideChat.map { $0.parentSessionID == "main-b" } ?? true }
        XCTAssertEqual(layout.tabs.selectedTab?.id, other)
        layout.tabs.selectVisibleTabs { $0.sideChat == nil }
        XCTAssertEqual(layout.selection, .changes)
    }

    func testTabsSplitAndRoundTrip() throws {
        var layout = InspectorLayout(selected: .browser)
        let browser = try XCTUnwrap(layout.tabs.selectedTab?.id)
        let original = layout.tabs.focusedPaneID
        layout.tabs.split(browser, beside: original, edge: .below)
        XCTAssertEqual(layout.tabs.panes.count, 2)
        layout.tabs.revealSideChat(for: "main")

        let saved = try JSONEncoder().encode(layout)
        XCTAssertEqual(InspectorLayout.restore(from: saved), layout)
        XCTAssertNil(InspectorLayout.restore(from: Data("{}".utf8)))

        layout.tabs.move(browser, to: original)
        XCTAssertEqual(layout.tabs.panes.first?.tabs.map(\.kind), [.changes, .browser])
        XCTAssertEqual(layout.tabs.panes.last?.tabs.map(\.kind), [.sideChat(InspectorSideChat(parentSessionID: "main"))])
    }

    func testFixedDestinationLayoutMigratesToTabsAndKeepsBrowserSession() throws {
        let browser = UUID()
        let toolPane = UUID()
        let run = UUID()
        let saved = """
            {"mode":"Inspector","browserID":"\(browser)","previousBrowserIDs":[],
             "tools":{"focusedPaneID":"\(toolPane)","panes":[{"id":"\(toolPane)","selectedTabID":"\(run)",
             "tabs":[{"id":"\(UUID())","tool":"Terminal"},{"id":"\(run)","tool":"Run"}]}]}}
            """
        let layout = try XCTUnwrap(InspectorLayout.restore(from: Data(saved.utf8)))
        XCTAssertEqual(layout.tabs.allTabs.map(\.kind), [.changes, .tool(.run)])
        XCTAssertEqual(layout.selection, .tool(.run))
        XCTAssertEqual(layout.browserID, browser)
    }

    func testLegacyLayoutRestoresSelectionAndRetainsTheBrowserSessionID() throws {
        let pane = UUID()
        let toolsTab = UUID()
        let browser = UUID()
        let review = UUID()
        let legacy = """
            {"focusedPaneID":"\(pane)","panes":[{"id":"\(pane)","selectedTabID":"\(toolsTab)","tabs":[
            {"id":"\(toolsTab)","mode":"Inspector","tool":"Views"},
            {"id":"\(browser)","mode":"Browser"},
            {"id":"\(review)","mode":"Review","review":"Changes"}
            ]}]}
            """

        let layout = try XCTUnwrap(InspectorLayout.restore(from: Data(legacy.utf8)))
        XCTAssertEqual(layout.selection, .tool(.views))
        XCTAssertEqual(layout.browserID, browser)
    }
}
