import XCTest
import WebKit
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    func testDashboardFromFreshPreview() async throws {
        let root = isolatedWebStoreRoot()
        let source = root.appending(path: "workspace")
        try WebDesignFingerprints.copyCleanSource(from: WebDesignTemplate.resolveDirectory(), to: source)
        let folder = source.appending(path: "src/app/dashboard")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let home = """
        'use client';
        export default function Home() {
          return <><nav><a data-rxcode-id="access-nav" href="/dashboard">Dashboard</a></nav>
            <main><button data-rxcode-id="signin" onClick={() => document.querySelector("dialog")?.showModal()}>Sign in</button>
            <dialog><a data-rxcode-id="preview-enter" href="/dashboard">Continue</a></dialog></main></>
        }
        """
        let destination = """
        export default function Page() {
          return <a href="/dashboard" aria-current="page">Dashboard</a>
        }
        """
        try home.write(to: source.appending(path: "src/app/page.tsx"), atomically: true, encoding: .utf8)
        try destination.write(to: folder.appending(path: "page.tsx"), atomically: true, encoding: .utf8)
        let routes = [WebDesignRoute(name: "Home", path: "/"), WebDesignRoute(name: "Dashboard", path: "/dashboard")]
        let metadata = WebDesignVersionMetadata(title: "Workspace", entryRoute: "/", routes: routes,
                                                sourceFolderPath: source.path, snapshotPath: nil, fileFingerprints: [:], dependencyVersions: [:])
        let original = try await WebDesignBuilder.preparePublishedPreview(baseURL: root, metadata: metadata)
        defer { original.server.stop() }
        var controllers: [WebDesignPreviewController] = []
        defer { for controller in controllers { controller.shutdown() } }
        for action in ["access-nav", "pages", "signin"] {
            let preview = try await WebDesignRenderVerifier.verify(candidate: original, captureSnapshot: false)
            let controller = WebDesignPreviewController()
            let version = DesignVersion(id: UUID(), planID: UUID(), number: 1, createdAt: .now,
                                        platform: .web, mock: nil, data: Data(), web: metadata)
            controllers.append(controller)
            controller.promote(preview, version: version)
            try await checkDashboard(controller, action: action, dashboard: routes[1])
        }
    }

    func checkDashboard(_ controller: WebDesignPreviewController, action: String, dashboard: WebDesignRoute) async throws {
        let web = try XCTUnwrap(controller.activeWebView)
        func settle(_ path: String) async throws {
            try await Task.sleep(for: .milliseconds(400))
            for _ in 0..<60 where web.isLoading || controller.currentPath != path {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func trace(_ stage: String) async throws {
            let tab = try await web.evaluateJavaScript("document.querySelector('[aria-current=page]')?.textContent?.trim() || (document.querySelector('dialog[open]') ? 'dialog' : 'Home')")
            print("TRACE \(action) \(stage) view=\(ObjectIdentifier(web)) url=\(web.url?.absoluteString ?? "-") site=\(tab as? String ?? "-") preview=\(controller.currentPath) back=\(web.backForwardList.backList.map { $0.url.path })")
            XCTAssertTrue(controller.activeWebView === web)
        }
        try await settle("/")
        try await trace("start")
        if action == "pages" {
            controller.navigate(to: dashboard)
        } else {
            let js = "const target = document.querySelector('[data-rxcode-id=\"\(action)\"]'); target.click(); return target.href || 'button';"
            let result = try await web.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
            print("TRACE \(action) requested=\(String(describing: result))")
        }
        if action == "signin" {
            try await settle("/")
            if try await web.evaluateJavaScript("!!document.querySelector('dialog[open]')") as? Bool == true {
                try await trace("dialog")
                _ = try await web.evaluateJavaScript("document.querySelector('[data-rxcode-id=preview-enter]').click(); true")
            }
        }
        try await settle(dashboard.path)
        try await trace("commit")
        XCTAssertEqual(controller.currentPath, dashboard.path)
        XCTAssertEqual(web.url?.path, dashboard.path)
        let selected = try await web.evaluateJavaScript("document.querySelector('[aria-current=page]')?.getAttribute('href') || ''")
        XCTAssertEqual(selected as? String, dashboard.path)
        XCTAssertTrue(controller.canGoBack)
        controller.reload()
        try await settle(dashboard.path)
        XCTAssertEqual(controller.currentPath, dashboard.path)
        try await trace("reload")
        controller.goBack()
        try await settle("/")
        XCTAssertEqual(controller.currentPath, "/")
        try await trace("back")
    }
}
