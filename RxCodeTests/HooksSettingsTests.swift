import AppKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class HooksSettingsTests: XCTestCase {
    func testManageHooksChoosesProjectBeforeEditingAndAppliesOnlyToThatProject() async throws {
        try await exerciseEditor(apply: true, appearance: .darkAqua)
    }

    func testCancellingProjectHooksLeavesDraftUnapplied() async throws {
        try await exerciseEditor(apply: false, appearance: .aqua)
    }

    private func exerciseEditor(apply: Bool, appearance: NSAppearance.Name) async throws {
        let persistence = MockAppStatePersistence()
        let state = AppState(persistence: persistence, startBackgroundServices: false)
        let first = Project(name: "Film Studio", path: "/Projects/film-studio")
        let selected = Project(name: "RxCode", path: "/Projects/RxCode")
        state.projects = [first, selected,
                          Project(name: "Lyric Studio", path: "/Projects/lyrics-translation"),
                          Project(name: "FineText", path: "/Projects/fine-text")]
        let hooks = [
            HookProfile(projectId: selected.id, name: "Lint", trigger: .beforeSessionStop),
            HookProfile(projectId: selected.id, name: "Project context"),
            HookProfile(projectId: selected.id, name: "Code Review", trigger: .afterSessionStop, action: .codeReview),
            HookProfile(projectId: selected.id, name: "Send Message", enabled: false, trigger: .afterSessionStop, action: .sendMessage)
        ]
        try await persistence.saveHookProfiles(hooks, projectId: selected.id)
        let previousTheme = ThemeStore.shared.current
        ThemeStore.shared.current = .claude
        defer { ThemeStore.shared.current = previousTheme }

        let root = HooksSettingsSection().environment(state).appThemeForeground()
            .padding(24).frame(width: 940, height: 680)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.appearance = NSAppearance(named: appearance)
        window.isReleasedWhenClosed = false
        window.center()
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)

        let manage = try await button("manage-hooks", in: window)
        XCTAssertTrue(state.hookProfilesByProject.isEmpty)
        XCTAssertEqual(manage.accessibilityPerformPress?(), true)
        let presentationDeadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < presentationDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.appearance = window.appearance
        sheet.makeKey()
        XCTAssertTrue(state.hookProfilesByProject.isEmpty)
        XCTAssertGreaterThanOrEqual(sheet.frame.height, 560)
        if apply { try await capture(sheet, name: "Hook projects") }
        let choose = try await button("hook-project-\(selected.id)", in: window, sheet: true)
        XCTAssertEqual(choose.accessibilityPerformPress?(), true)
        try await capture(sheet, name: apply ? "Hook editor dark" : "Hook editor light")
        let duplicate = try await button(String(localized: "Duplicate Hook"), in: window, sheet: true)
        let frame = try XCTUnwrap(duplicate.accessibilityFrame?())
        XCTAssertGreaterThan(sheet.frame.maxY - frame.midY, 48)
        XCTAssertEqual(state.hookProfiles(for: selected.id), hooks)
        XCTAssertEqual(duplicate.accessibilityPerformPress?(), true)
        XCTAssertEqual(state.hookProfiles(for: selected.id), hooks)
        let action = try await button(apply ? String(localized: "Apply") : String(localized: "Cancel"), in: window, sheet: true)
        XCTAssertEqual(action.accessibilityPerformPress?(), true)
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(state.hookProfilesByProject[first.id])
        let result = state.hookProfiles(for: selected.id)
        if apply {
            XCTAssertEqual(result.count, hooks.count + 1)
            XCTAssertTrue(result.allSatisfy { $0.projectId == selected.id })
            XCTAssertTrue(result.contains { $0.name == "Lint (copy)" })
        } else {
            XCTAssertEqual(result, hooks)
        }
    }

    private func button(_ name: String, in window: NSWindow, sheet: Bool = false) async throws -> AnyObject {
        func findButton() -> AnyObject? {
            var elements: [AnyObject] = (sheet ? window.attachedSheet : window).map { [$0] } ?? []
            while let element = elements.popLast() {
                if element.accessibilityIdentifier?() == name ||
                    (element.accessibilityRole?() == .button &&
                        (element.accessibilityLabel?() == name || element.accessibilityTitle?() == name)) {
                    return element
                }
                if let children = element.accessibilityChildren?() {
                    elements.append(contentsOf: children.map { $0 as AnyObject })
                }
            }
            return nil
        }
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let match = findButton() { return match }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(findButton(), "Missing button \(name)")
    }

    private func capture(_ window: NSWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(450))
        let content = try XCTUnwrap(window.contentView)
        let view = content.superview ?? content
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
