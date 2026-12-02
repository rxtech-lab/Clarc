import RxCodeCore
import WebKit
import XCTest
@testable import RxCode

@MainActor
final class WorkspaceBrowserTests: XCTestCase {
    func testDesignSelectionAndAgentControlsUseTheSameDOMAndWindow() async throws {
        let app = AppState(startBackgroundServices: false)
        let window = WindowState()
        let design = WorkspaceDesignSession()
        window.currentSessionId = "design-thread"
        design.window = window
        app.designSessions[ObjectIdentifier(window)] = design
        let tab = design.browser.addTab()
        tab.webView.frame = .init(x: 0, y: 0, width: 400, height: 300)
        let url = try XCTUnwrap(URL(string: "https://fixture.example/design"))
        tab.webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: """
        <title>Design fixture</title>
        <style>
        input,button{position:absolute;box-sizing:border-box;margin:0}
        input{left:0;top:0;width:180px;height:50px}
        button{left:20px;top:80px;width:90px;height:32px}
        </style>
        <input id="draft" aria-label="Task title"><button id="apply" onclick="this.textContent='Applied'">Apply</button>
        """)
        for _ in 0..<100 where tab.webView.title != "Design fixture" { try await Task.sleep(for: .milliseconds(50)) }
        let selected = try await tab.inspectPage("pick", point: CGPoint(x: 0.1, y: 0.1))
        XCTAssertEqual(selected["selector"], .string("#draft"))
        XCTAssertEqual(selected["label"], .string("Task title"))
        let size = tab.webView.frame.size
        let draftBounds = await tab.designHoverBounds(at: CGPoint(x: 40, y: 30), size: size)
        let applyBounds = await tab.designHoverBounds(at: CGPoint(x: 40, y: 90), size: size)
        let outsideBounds = await tab.designHoverBounds(at: CGPoint(x: -1, y: 90), size: size)
        XCTAssertEqual(draftBounds, CGRect(x: 0, y: 0, width: 180, height: 50))
        XCTAssertEqual(applyBounds, CGRect(x: 20, y: 80, width: 90, height: 32))
        XCTAssertNil(outsideBounds)
        func call(_ name: String, _ extra: [String: JSONValue] = [:]) async throws -> JSONValue {
            var fields = extra
            fields["tab_id"] = .string(tab.id.uuidString)
            return try await app.ideHandleToolCall(name: name, arguments: .object(fields), sessionKey: "design-thread")
        }
        let elements = try await call("ide__browser_inspect")
        guard case .array(let entries) = elements else { return XCTFail("Missing DOM elements") }
        XCTAssertEqual(entries.count, 2)
        _ = try await call("ide__browser_type", ["selector": .string("#draft"), "text": .string("A refined title")])
        _ = try await call("ide__browser_click", ["selector": .string("#apply")])
        let value = try await tab.webView.evaluateJavaScript("document.querySelector('#draft').value + ' ' + document.querySelector('#apply').textContent")
        XCTAssertEqual(value as? String, "A refined title Applied")
        do {
            _ = try await app.ideHandleToolCall(name: "ide__browser_tabs", arguments: .object([:]), sessionKey: "other-thread")
            XCTFail("An unrelated thread accessed the window.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("workspace window")) }
        let names = Set(IDEToolRegistry.designTools.map(\.name))
        XCTAssertEqual(names.count, IDEToolRegistry.designTools.count)
        for name in ["ide__browser_click", "ide__simulator_tap", "ide__app_screenshot", "ide__swiftui_preview", "ide__document_preview"] {
            XCTAssertTrue(names.contains(name))
            XCTAssertEqual(ToolCall(id: "id", name: "mcp__rxcode-ide__\(name)").displayedToolName, name)
            XCTAssertEqual(ToolCall(id: "id", name: "mcpToolCall", input: ["tool": .string(name)]).displayedToolName, name)
        }
    }

    func testSwiftPreviewRetriesWithTheSchemeOwningTheSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = root.appendingPathComponent("Beta/Panel.swift")
        let renderer: JSONValue = [
            "name": "RenderPreview",
            "inputSchema": ["properties": ["workspaceIdentifier": [:], "sourceFilePath": [:], "previewDefinitionIndexInFile": [:], "timeout": [:]]]
        ]
        let schema = [renderer] + ["XcodeRead", "XcodeListSchemes", "GetFileCompilerFlags", "XcodeSwitchScheme"].map {
            JSONValue.object(["name": .string($0)])
        }
        var activeScheme = "Alpha"
        var renders = 0
        let data = try await XcodeDesignPreview.render(file: file, project: root, index: 2, workspaceID: "fixture", scheme: "", schema: schema) { tool, args in
            XCTAssertEqual(args["workspaceIdentifier"], "fixture")
            switch tool {
            case "XcodeRead":
                return ["structuredContent": ["filePath": "Fixture/Views/Panel.swift"]]
            case "RenderPreview":
                renders += 1
                XCTAssertEqual(args["sourceFilePath"], "Fixture/Views/Panel.swift")
                XCTAssertEqual(args["previewDefinitionIndexInFile"], 2)
                XCTAssertEqual(args["timeout"]?.numberValue, Double(XcodeDesignPreview.renderTimeoutSeconds))
                if activeScheme == "Beta" { return ["content": [["type": "image", "data": "AQI="]]] }
                return ["isError": true, "content": [["text": #"{"data":"PreviewBlockedReason: Active scheme does not build this file","type":"error"}"#]]]
            case "XcodeListSchemes":
                return ["structuredContent": ["schemes": [
                    ["name": "Alpha", "isActive": true], ["name": "Gamma", "isActive": false], ["name": "Beta", "isActive": false]
                ]]]
            case "GetFileCompilerFlags":
                XCTAssertEqual(args["filePath"], "Fixture/Views/Panel.swift")
                if args["targetName"] == "Beta" { return ["structuredContent": ["compilerFlags": ""]] }
                return ["isError": true]
            case "XcodeSwitchScheme":
                activeScheme = try XCTUnwrap(args["schemeName"]?.stringValue)
                return ["structuredContent": ["activeSchemeName": .string(activeScheme)]]
            default:
                throw IDEToolError.unknownTool(tool)
            }
        }
        XCTAssertEqual(renders, 2)
        XCTAssertEqual(data, Data([1, 2]))
    }

    func testXcodePreviewResponsesAndAndroidElementHitTesting() throws {
        let listing = JSONValue.object(["content": .array([.object(["text": .string("* tabIdentifier: windowtab1, workspacePath: /other/App.xcodeproj\n* tabIdentifier: windowtab2, workspacePath: /work/Atlas/Atlas.xcodeproj")])])])
        XCTAssertEqual(XcodeDesignPreview.matchingWorkspace(in: listing, root: "/work/Atlas"), "windowtab2")
        XCTAssertNil(XcodeDesignPreview.matchingWorkspace(in: listing, root: "/work/At"))
        let workspace = URL(fileURLWithPath: "/tmp").appendingPathComponent("\(UUID()).xcodeproj", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let opened = JSONValue.object(["structuredContent": .object([
            "workspacePath": .string(workspace.path),
            "workspaceIdentifier": .string("workspace-42"),
        ])])
        XCTAssertEqual(XcodeDesignPreview.matchingWorkspace(in: opened, root: "/private" + workspace.path), "workspace-42")
        let bytes = Data([0, 1, 2])
        let image = JSONValue.object(["content": .array([.object(["type": .string("image"), "data": .string(bytes.base64EncodedString())])])])
        XCTAssertEqual(try XcodeDesignPreview.snapshot(in: image), bytes)
        let xml = #"<hierarchy><node class="Layout" bounds="[0,0][300,500]"><node class="Button" resource-id="app:id/save" text="Save" bounds="[20,30][90,65]"/></node></hierarchy>UI hierarchy dumped"#
        XCTAssertTrue(AndroidDesignElement.at(CGPoint(x: 45, y: 48), in: Data(xml.utf8))?.contains("app:id/save") == true)
        XCTAssertNil(AndroidDesignElement.at(CGPoint(x: 800, y: 500), in: Data(xml.utf8)))
    }

    func testAddressEntryAcceptsWebAndLocalDevelopmentURLs() {
        XCTAssertEqual(WorkspaceBrowser.webAddress("example.org/preview?q=2")?.absoluteString, "https://example.org/preview?q=2")
        XCTAssertEqual(WorkspaceBrowser.webAddress(" localhost:3000/page ")?.absoluteString, "http://localhost:3000/page")
        XCTAssertEqual(WorkspaceBrowser.webAddress("[::1]:8080")?.absoluteString, "http://[::1]:8080")
        XCTAssertEqual(WorkspaceBrowser.webAddress("https://localhost:8443")?.scheme, "https")
        for invalid in ["", "two words", "/tmp/preview", "https://", "file:///tmp/test", "rxcode://widget/tasks", "javascript:alert(1)"] {
            XCTAssertNil(WorkspaceBrowser.webAddress(invalid), invalid)
        }
    }

    func testLinkOpeningANewWindowCreatesASeparateLiveTab() async throws {
        let browser = WorkspaceBrowser()
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let first = browser.addTab(configuration: config)
        let host = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 350), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = first.webView
        defer { host.orderOut(nil) }
        let url = try XCTUnwrap(URL(string: "https://fixture.example/popup"))
        first.webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: "<title>First</title><a id='next' target='_blank' href='about:blank'>Open preview</a>")
        for _ in 0..<100 where first.webView.title != "First" { try await Task.sleep(for: .milliseconds(50)) }
        _ = try await first.webView.evaluateJavaScript("document.querySelector('#next').click()")
        for _ in 0..<100 where browser.tabs.count != 2 { try await Task.sleep(for: .milliseconds(50)) }
        let second = try XCTUnwrap(browser.selectedTab)
        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertNotEqual(second.id, first.id)
        browser.close(second.id)
        XCTAssertTrue(browser.selectedTab === first)
        XCTAssertEqual(first.webView.title, "First")
    }

    func testSwitchingAndClosingTabsPreservesTheOtherPage() async throws {
        let browser = WorkspaceBrowser()
        let first = browser.addTab()
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://fixture.example/one")))
        first.webView.loadSimulatedRequest(request, responseHTML: "<title>First page</title><input id='draft'>")
        for _ in 0..<100 where first.webView.title != "First page" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(first.webView.title, "First page")
        _ = try await first.webView.evaluateJavaScript("document.getElementById('draft').value = 'preserved'")
        let middle = browser.addTab()
        let last = browser.addTab()
        browser.close(middle.id)
        XCTAssertEqual(browser.selectedID, last.id)
        browser.close(last.id)
        XCTAssertTrue(browser.selectedTab === first)
        let value = try await first.webView.evaluateJavaScript("document.getElementById('draft').value")
        XCTAssertEqual(value as? String, "preserved")
        browser.close(first.id)
        XCTAssertEqual(browser.tabs.count, 1)
        XCTAssertNil(browser.selectedTab?.address)
        XCTAssertNotEqual(browser.selectedID, first.id)
    }

    private func makePresentedPreviewDesign(window: WindowState, defaults: WorkspaceDefaults) -> WorkspaceDesignSession {
        window.generalRoute = nil
        let design = WorkspaceDesignSession(window: window, defaults: defaults)
        design.setChatPresented(true, id: UUID())
        return design
    }

    func testInspectorPreviewRestoresDocumentAndRemembersClose() async {
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let key = defaults.key(AppStorageKeys.rightInspectorLayout)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let document = WorkspacePreviewSession.Source.document(URL(fileURLWithPath: "/tmp/design.md"))
        do {
            let window = WindowState()
            window.currentSessionId = "design"
            window.restoreInspectorLayout(forKey: key)
            window.inspectorMode = .preview
            let original = makePresentedPreviewDesign(window: window, defaults: defaults)
            await original.preview.open(document)
        }

        let reopened = WindowState()
        reopened.currentSessionId = "design"
        reopened.restoreInspectorLayout(forKey: key)
        XCTAssertEqual(reopened.inspectorMode, .preview)
        do {
            let restored = makePresentedPreviewDesign(window: reopened, defaults: defaults)
            await restored.preview.restorePreviewIfNeeded()
            XCTAssertEqual(restored.preview.source, document)
            restored.preview.reset()
        }

        let afterClose = makePresentedPreviewDesign(window: reopened, defaults: defaults)
        await afterClose.preview.restorePreviewIfNeeded()
        XCTAssertNil(afterClose.preview.source)
        XCTAssertEqual(afterClose.preview.savedPreviews.map(\.source), [document])
    }

    func testInspectorPreviewRestoresCapturedImageWithoutLiveTarget() async throws {
        struct StoredPreviewHistory: Encodable {
            let entries: [WorkspacePreviewSession.PreviewEntry]
            let selectedID: UUID
        }
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let window = WindowState()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let file = URL(fileURLWithPath: "/tmp/Panel.swift")
        let sources: [WorkspacePreviewSession.Source] = [
            .target(DesignTarget(platform: .macOS, identifier: "offline", name: "Design")),
            .swift(file: file, root: file.deletingLastPathComponent(), index: 2, workspace: "tab", scheme: "App")
        ]
        for (offset, source) in sources.enumerated() {
            let threadID = "design-\(offset)"
            window.currentSessionId = threadID
            let url = WorkspacePreviewSession.indexURL(for: threadID, defaults: defaults)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let entry = WorkspacePreviewSession.PreviewEntry(id: UUID(), source: source)
            try data.write(to: entry.imageURL(beside: url))
            try PropertyListEncoder().encode(StoredPreviewHistory(entries: [entry], selectedID: entry.id)).write(to: url)
            let design = makePresentedPreviewDesign(window: window, defaults: defaults)
            let restored = design.preview
            await restored.restorePreviewIfNeeded()
            XCTAssertEqual(restored.source, source)
            XCTAssertEqual(restored.image?.size, CGSize(width: 4, height: 2))
            XCTAssertNil(restored.error)
            let document = WorkspacePreviewSession.Source.document(file)
            await restored.open(document)
            XCTAssertEqual(restored.savedPreviews.map(\.source), [document, source])
            await restored.open(source, useSavedImage: true)
            XCTAssertEqual(restored.image?.size, CGSize(width: 4, height: 2))
        }
    }

    func testPreviewHistoryFollowsTheSelectedThread() async {
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let window = WindowState()
        let first = WorkspacePreviewSession.Source.document(URL(fileURLWithPath: "/tmp/one/design.md"))
        let second = WorkspacePreviewSession.Source.document(URL(fileURLWithPath: "/tmp/two/design.md"))
        let design = makePresentedPreviewDesign(window: window, defaults: defaults)

        window.currentSessionId = "first"
        await design.preview.open(first)
        window.currentSessionId = "second"
        XCTAssertNil(design.preview.source)
        await design.preview.restorePreviewIfNeeded()
        XCTAssertTrue(design.preview.savedPreviews.isEmpty)
        await design.preview.open(second)

        window.currentSessionId = nil
        XCTAssertNil(design.preview.source)
        await design.preview.open(first)
        XCTAssertEqual(design.preview.source, first)
        XCTAssertTrue(design.preview.savedPreviews.isEmpty)

        window.currentSessionId = "first"
        await design.preview.restorePreviewIfNeeded()
        XCTAssertEqual(design.preview.savedPreviews.map(\.source), [first])
        XCTAssertEqual(design.preview.source, first)
        window.currentSessionId = "second"
        await design.preview.restorePreviewIfNeeded()
        XCTAssertEqual(design.preview.savedPreviews.map(\.source), [second])
        XCTAssertEqual(design.preview.source, second)

        window.generalRoute = .tasks
        XCTAssertEqual(window.currentSessionId, "second")
        XCTAssertNil(design.preview.source)
        XCTAssertTrue(design.preview.savedPreviews.isEmpty)
        window.generalRoute = nil
        await design.preview.restorePreviewIfNeeded()
        XCTAssertEqual(design.preview.source, second)
    }

    func testBackgroundDocumentPreviewIsSavedForTheCallingThread() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Design.md")
        try "# Design".write(to: file, atomically: true, encoding: .utf8)
        let app = AppState(startBackgroundServices: false)
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let project = Project(name: "Design", path: root.path)
        app.allSessionSummaries = [ChatSession(id: "background", projectId: project.id).summary]
        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = "foreground"
        window.inspectorMode = .changes
        let design = makePresentedPreviewDesign(window: window, defaults: defaults)
        app.designSessions[ObjectIdentifier(window)] = design

        _ = try await app.handleDesignTool("ide__document_preview", arguments: ["path": "Design.md"], sessionKey: "background")

        XCTAssertEqual(window.inspectorMode, .changes)
        XCTAssertTrue(design.preview.savedPreviews.isEmpty)
        XCTAssertNil(design.preview.source)
        window.currentSessionId = "background"
        await design.preview.restorePreviewIfNeeded()
        XCTAssertEqual(design.preview.savedPreviews.map(\.source.title), ["Design.md"])
        XCTAssertEqual(design.preview.source?.title, "Design.md")
    }

    func testPreviewHistorySurvivesThreadIDPromotion() async {
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let window = WindowState()
        window.currentSessionId = "pending"
        let document = WorkspacePreviewSession.Source.document(URL(fileURLWithPath: "/tmp/design.md"))
        do {
            let design = makePresentedPreviewDesign(window: window, defaults: defaults)
            await design.preview.open(document)
            WorkspacePreviewSession.redirectThread(from: "pending", to: "permanent", defaults: defaults)
            window.currentSessionId = "permanent"
            XCTAssertEqual(design.preview.source, document)
        }
        let reopened = makePresentedPreviewDesign(window: window, defaults: defaults)
        await reopened.preview.restorePreviewIfNeeded()
        XCTAssertEqual(reopened.preview.savedPreviews.map(\.source), [document])
        XCTAssertEqual(reopened.preview.source, document)
    }

    func testInspectorBrowserRestoresPagesAcrossDestinationAndToolSplits() throws {
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let layoutKey = defaults.key(AppStorageKeys.rightInspectorLayout)
        let window = WindowState()
        window.restoreInspectorLayout(forKey: layoutKey)
        let browserID = window.inspectorLayout.browserID
        let run = try XCTUnwrap(window.inspectorLayout.tools.panes[0].tabs.first { $0.tool == .run })
        window.inspectorLayout.tools.split(run.id, beside: window.inspectorLayout.tools.focusedPaneID, edge: .below)
        let design = WorkspaceDesignSession(window: window, defaults: defaults)
        defer {
            UserDefaults.standard.removeObject(forKey: defaults.key("inspectorBrowserSession.\(browserID.uuidString)"))
            UserDefaults.standard.removeObject(forKey: layoutKey)
        }

        let firstPage = try XCTUnwrap(URL(string: "http://localhost:1/first?query=one#section"))
        let removedPage = try XCTUnwrap(URL(string: "http://localhost:1/removed"))
        let secondPage = try XCTUnwrap(URL(string: "http://localhost:1/second"))
        let browser = design.inspectorBrowser
        browser.addTab(url: firstPage)
        let removed = browser.addTab(url: removedPage, activate: false)
        let blank = browser.addTab(activate: false)
        browser.selectedID = blank.id
        browser.close(removed.id)

        let originalPane = window.inspectorLayout.destinations.focusedPaneID
        window.inspectorLayout.destinations.split(.browser, beside: originalPane, edge: .below)
        window.inspectorTab = .run
        XCTAssertEqual(window.inspectorLayout.destinations.panes.compactMap(\.selectedTab), [.inspector, .browser])
        window.inspectorMode = .changes
        XCTAssertEqual(window.inspectorLayout.destinations.panes.compactMap(\.selectedTab), [.changes, .browser])
        window.inspectorMode = .browser
        XCTAssertTrue(design.inspectorBrowser.selectedTab === blank)

        let reopenedWindow = WindowState()
        reopenedWindow.restoreInspectorLayout(forKey: layoutKey)
        XCTAssertEqual(reopenedWindow.inspectorLayout.destinations, window.inspectorLayout.destinations)
        XCTAssertEqual(reopenedWindow.inspectorLayout.browserID, browserID)
        XCTAssertEqual(reopenedWindow.inspectorLayout.tools.panes.count, 2)
        let restored = WorkspaceDesignSession(window: reopenedWindow, defaults: defaults).inspectorBrowser
        restored.restoreSessionIfNeeded()
        XCTAssertEqual(restored.tabs.map(\.requestedURL), [firstPage, nil])
        XCTAssertEqual(restored.selectedID, restored.tabs.last?.id)

        let openedFromLink = WorkspaceDesignSession(window: reopenedWindow, defaults: defaults).inspectorBrowser
        openedFromLink.open(secondPage)
        XCTAssertEqual(openedFromLink.tabs.map(\.requestedURL), [firstPage, secondPage])
        XCTAssertEqual(openedFromLink.selectedTab?.requestedURL, secondPage)
    }

    func testLegacyInspectorBrowserPanesMergeOnceIntoTheBrowserDestination() throws {
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let layoutKey = defaults.key(AppStorageKeys.rightInspectorLayout)
        let top = UUID()
        let bottom = UUID()
        let first = UUID()
        let second = UUID()
        let legacy = """
            {"focusedPaneID":"\(bottom)","panes":[
            {"id":"\(top)","selectedTabID":"\(first)","tabs":[{"id":"\(first)","mode":"Browser"}]},
            {"id":"\(bottom)","selectedTabID":"\(second)","tabs":[{"id":"\(second)","mode":"Browser"}]}]}
            """
        func sessionKey(_ id: UUID) -> String { defaults.key("inspectorBrowserSession.\(id.uuidString)") }
        UserDefaults.standard.set(Data(legacy.utf8), forKey: layoutKey)
        let firstPage = try XCTUnwrap(URL(string: "http://localhost:1/first"))
        let secondPage = try XCTUnwrap(URL(string: "http://localhost:1/second"))
        WorkspaceBrowser(sessionKey: sessionKey(first)).addTab(url: firstPage)
        WorkspaceBrowser(sessionKey: sessionKey(second)).addTab(url: secondPage)

        let window = WindowState()
        window.restoreInspectorLayout(forKey: layoutKey)
        let merged = WorkspaceDesignSession(window: window, defaults: defaults).inspectorBrowser
        defer {
            for id in [first, second, window.inspectorLayout.browserID] {
                UserDefaults.standard.removeObject(forKey: sessionKey(id))
            }
            UserDefaults.standard.removeObject(forKey: layoutKey)
        }
        merged.restoreSessionIfNeeded()
        XCTAssertEqual(merged.tabs.map(\.requestedURL), [secondPage, firstPage])
        XCTAssertEqual(merged.selectedTab?.requestedURL, secondPage)

        let reopened = WindowState()
        reopened.restoreInspectorLayout(forKey: layoutKey)
        let restored = WorkspaceDesignSession(window: reopened, defaults: defaults).inspectorBrowser
        restored.restoreSessionIfNeeded()
        XCTAssertEqual(restored.tabs.map(\.requestedURL), [secondPage, firstPage])
    }

    func testDetachedBrowserSessionKeepsItsOwnTabsAndRemembersClosingTheLastPage() throws {
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        let instanceID = UUID()
        defer { UserDefaults.standard.removeObject(forKey: defaults.key("browserSheetSession.\(instanceID.uuidString)")) }
        let browser = WorkspaceDesignSession(defaults: defaults, browserSheetID: instanceID).browser
        let url = try XCTUnwrap(URL(string: "http://localhost:1/detached"))
        browser.open(url)

        let other = WorkspaceDesignSession(defaults: defaults, browserSheetID: UUID()).browser
        other.restoreSessionIfNeeded()
        XCTAssertTrue(other.tabs.isEmpty)

        let reopened = WorkspaceDesignSession(defaults: defaults, browserSheetID: instanceID).browser
        reopened.restoreSessionIfNeeded()
        let page = try XCTUnwrap(reopened.selectedTab)
        XCTAssertEqual(page.requestedURL, url)
        reopened.close(page.id)

        let afterClose = WorkspaceDesignSession(defaults: defaults, browserSheetID: instanceID).browser
        afterClose.restoreSessionIfNeeded()
        XCTAssertEqual(afterClose.tabs.count, 1)
        XCTAssertNil(try XCTUnwrap(afterClose.selectedTab).requestedURL)
    }

    func testBrowserSessionSavesHistoryNavigationAndANewAddressBeforeItLoads() async throws {
        let suite = "BrowserSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let browser = WorkspaceBrowser(sessionKey: "tabs", defaults: defaults)
        let tab = browser.addTab()
        let initial = try XCTUnwrap(URL(string: "http://localhost:1/initial"))
        let next = try XCTUnwrap(URL(string: "http://localhost:1/next#details"))
        tab.webView.loadSimulatedRequest(URLRequest(url: initial), responseHTML: "<title>Navigation fixture</title>")
        for _ in 0..<100 where tab.webView.title != "Navigation fixture" { try await Task.sleep(for: .milliseconds(50)) }
        _ = try await tab.webView.evaluateJavaScript("history.pushState(null, '', '/next#details')")
        for _ in 0..<100 where tab.restorableAddress != next { try await Task.sleep(for: .milliseconds(50)) }

        let afterNavigation = WorkspaceBrowser(sessionKey: "tabs", defaults: defaults)
        afterNavigation.restoreSessionIfNeeded()
        XCTAssertEqual(afterNavigation.selectedTab?.requestedURL, next)

        let pending = try XCTUnwrap(URL(string: "http://localhost:1/pending"))
        tab.load(pending)
        let afterRequest = WorkspaceBrowser(sessionKey: "tabs", defaults: defaults)
        afterRequest.restoreSessionIfNeeded()
        XCTAssertEqual(afterRequest.selectedTab?.requestedURL, pending)
    }

}
