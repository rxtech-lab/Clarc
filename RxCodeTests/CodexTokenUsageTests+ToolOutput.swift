import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

extension CodexTokenUsageTests {
    func testGeneratedImageOutputPreservesSavedPathWithoutBase64() throws {
        let output = CodexAppServer.imageGenerationOutput(from: [
            "type": .string("imageGeneration"), "savedPath": .string("/tmp/generated image.png"),
            "result": .string("large-image-payload"), "status": .string("completed")
        ])
        let object = try JSONDecoder().decode([String: JSONValue].self, from: Data(output.utf8))
        XCTAssertEqual(object["savedPath"], .string("/tmp/generated image.png"))
        XCTAssertNil(object["result"])
    }

    func testGeneratedImageOutputPersistsBase64WhenNoSavedPathExists() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = Data("image bytes".utf8)
        let output = CodexAppServer.imageGenerationOutput(from: [
            "type": .string("imageGeneration"), "result": .string(bytes.base64EncodedString()),
            "status": .string("completed")
        ], directory: directory)
        let object = try JSONDecoder().decode([String: JSONValue].self, from: Data(output.utf8))
        guard case .string(let path) = object["savedPath"] else {
            return XCTFail("Expected a saved generated image path")
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        XCTAssertNil(object["result"])
    }

    func testFailedImageGenerationPreservesFailureWithoutCreatingAFile() throws {
        let output = CodexAppServer.toolOutput(from: [
            "type": .string("imageGeneration"), "result": .string(""),
            "status": .string("failed"), "failure": .object(["type": .string("usageLimitExceeded")])
        ])
        let object = try JSONDecoder().decode([String: JSONValue].self, from: Data(output.utf8))
        XCTAssertNotNil(object["failure"])
        XCTAssertNil(object["savedPath"])
        XCTAssertNil(object["result"])
    }

    func testCommandExecutionParsingExtractsAggregatedOutputAndIgnoresReasoningItems() async {
        let server = CodexAppServer()
        let execName = await server.toolName(from: [
            "id": .string("exec-1"),
            "type": .string("commandExecution"),
            "command": .string("/bin/zsh -lc 'git status --short'"),
        ])
        let reasoningName = await server.toolName(from: [
            "id": .string("rs_123"),
            "type": .string("reasoning"),
            "summary": .array([.string("Inspecting files")]),
        ])
        XCTAssertEqual(execName, "Bash")
        XCTAssertEqual(reasoningName, "message")

        let rawItem: [String: JSONValue] = [
            "id": .string("exec-1"),
            "type": .string("commandExecution"),
            "command": .string("/bin/zsh -lc 'python3 update.py'"),
            "cwd": .string("/repo"),
            "aggregatedOutput": .string("updated 2 files\n"),
            "status": .string("completed"),
        ]
        XCTAssertEqual(CodexAppServer.toolOutput(from: rawItem), "updated 2 files\n")

        let sanitized = CodexAppServer.sanitizedToolInput(from: rawItem)
        XCTAssertEqual(sanitized["command"], .string("/bin/zsh -lc 'python3 update.py'"))
        XCTAssertEqual(sanitized["cwd"], .string("/repo"))
        XCTAssertNil(sanitized["aggregatedOutput"])
    }

    func testBundledComputerUseEmitsWindowsFromAccessibilityState() async {
        // Real Codex output puts app instructions before the header.
        let item = computerUseItem(surface: [
            "kind": .string("computerUse"),
            "app": .object(["kind": .string("appId"), "appId": .string("com.google.Chrome")]),
        ], content: [
            .object(["type": .string("text"), "text": .string("<app_specific_instructions>\n## Browser Computer Use\n</app_specific_instructions>\nWindow: \"Who's using Chrome?\", App: Google Chrome.\n0 standard window")]),
        ])
        var unrelated = item
        unrelated.removeValue(forKey: "pluginId")
        var failed = item
        failed["status"] = .string("failed")

        let (events, continuation) = AsyncStream<StreamEvent>.makeStream()
        let server = CodexAppServer()
        await server.emitToolCompletion(item: unrelated, continuation: continuation)
        await server.emitToolCompletion(item: failed, continuation: continuation)
        await server.emitToolCompletion(item: item, continuation: continuation)
        continuation.finish()

        var windows: [ComputerUseMonitorWindow] = []
        for await event in events {
            if case .computerUseWindows(let observed) = event { windows += observed }
        }
        XCTAssertEqual(windows.map(\.id), [.native(appID: "com.google.Chrome")])
        XCTAssertEqual(windows.first?.title, "Who's using Chrome?")
        XCTAssertEqual(windows.first?.appName, "Google Chrome")
        XCTAssertEqual(windows.first?.nativeTarget, ComputerUseNativeWindowTarget(appID: "com.google.Chrome", windowTitle: "Who's using Chrome?"))
    }

    func testComputerUseDiffAndNestedResultsKeepTheKnownAppName() throws {
        let surface: [String: JSONValue] = [
            "kind": .string("computerUse"),
            "app": .object(["kind": .string("appId"), "appId": .string("com.apple.dt.Xcode")]),
        ]
        let full = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string("Window: \"RxCode\", App: Xcode.\n0 standard window")]),
        ])).first)
        let diff = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string("The following is a diff from the previous accessibility tree for Window: \"RxCode — Build\" with ~ and + representing changed and added elements, respectively.")]),
        ])).first)
        let nestedJSON = #"{"content":[{"type":"text","text":"There has been no change in the accessibility tree for Window: \"RxCode — Build\"."}]}"#
        let nested = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string(nestedJSON)]),
        ])).first)
        let headerless = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: computerUseItem(surface: surface, content: [
            .object(["type": .string("text"), "text": .string("clicked")]),
        ])).first)

        XCTAssertEqual(diff.windowTitle, "RxCode — Build")
        XCTAssertNil(diff.appName)
        XCTAssertEqual(nested.windowTitle, "RxCode — Build")
        XCTAssertNil(headerless.windowTitle)

        let merged = full.updated(with: diff).updated(with: nested).updated(with: headerless)
        XCTAssertEqual(merged.id, .native(appID: "com.apple.dt.Xcode"))
        XCTAssertEqual(merged.title, "RxCode — Build")
        XCTAssertEqual(merged.appName, "Xcode")
        XCTAssertEqual(merged.windowTitle, "RxCode — Build")
    }

    func testComputerUseBrowserPreviewReadsTheInlineScreenshot() throws {
        let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let item = computerUseItem(surface: [
            "kind": .string("browserUse"),
            "browserId": .string("browser-1"),
            "screenshot": .object([
                "tabId": .string("tab-2"),
                "pageUrl": .string("https://example.com/page"),
                "url": .string("data:image/png;base64,\(pixel)"),
            ]),
        ])

        let window = try XCTUnwrap(ComputerUseMonitorWindow.observed(in: item).first)
        XCTAssertEqual(window.id, .browser(browserID: "browser-1", tabID: "tab-2"))
        XCTAssertEqual(window.title, "example.com")
        XCTAssertEqual(window.preview?.width, 1)
        XCTAssertNil(window.nativeTarget)
    }

    private func computerUseItem(surface: [String: JSONValue], content: [JSONValue] = []) -> [String: JSONValue] {
        [
            "id": .string("tool-1"),
            "type": .string("mcpToolCall"),
            "server": .string("cua_repl"),
            "tool": .string("js"),
            "pluginId": .string("unified-computer-use@openai-bundled"),
            "status": .string("completed"),
            "result": .object([
                "_meta": .object(["codex/toolSurface": .object(surface)]),
                "content": .array(content),
            ]),
        ]
    }
}
