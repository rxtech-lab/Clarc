import AppKit
import Foundation
import RxCodeCore
import WebKit

struct WebPickedElement: Identifiable, Equatable {
    let id = UUID()
    let versionID: UUID
    let pagePath: String
    let pageName: String
    let elementID: String
    let elementLabel: String
    var selectedText: String? = nil
    var anchorRect: CGRect? = nil
}

/// Verified offscreen render result ready to be promoted into a live Design Studio window.
@MainActor
final class WebDesignVerifiedPreview {
    let webView: WKWebView
    let server: WebDesignPreviewServer
    let snapshotPNG: Data?
    let routeElementIDs: [String: [String]]
    let elementLabels: [String: String]

    init(
        webView: WKWebView,
        server: WebDesignPreviewServer,
        snapshotPNG: Data?,
        routeElementIDs: [String: [String]],
        elementLabels: [String: String]
    ) {
        self.webView = webView
        self.server = server
        self.snapshotPNG = snapshotPNG
        self.routeElementIDs = routeElementIDs
        self.elementLabels = elementLabels
    }

    func release() {
        webView.stopLoading()
        server.stop(removeWorkingDirectory: true)
    }
}

/// Holds freshly verified candidate previews so an open Design Studio window promotes them without rebuilding.
@MainActor
final class WebDesignPreparedRegistry {
    static let shared = WebDesignPreparedRegistry()

    private struct Entry {
        let preview: WebDesignVerifiedPreview
        let cleanupTask: Task<Void, Never>
    }

    private var entries: [UUID: Entry] = [:]
    private var openStudioCounts: [UUID: Int] = [:]

    func registerOpenStudio(planID: UUID) {
        openStudioCounts[planID, default: 0] += 1
    }

    func unregisterOpenStudio(planID: UUID) {
        let remaining = max(0, (openStudioCounts[planID] ?? 1) - 1)
        if remaining == 0 {
            openStudioCounts.removeValue(forKey: planID)
        } else {
            openStudioCounts[planID] = remaining
        }
    }

    func hasOpenStudio(planID: UUID) -> Bool {
        (openStudioCounts[planID] ?? 0) > 0
    }

    func store(_ preview: WebDesignVerifiedPreview, for versionID: UUID, planID: UUID) {
        if let existing = entries.removeValue(forKey: versionID) {
            existing.cleanupTask.cancel()
            existing.preview.release()
        }
        // Keep briefly for an opening studio window; release automatically if unclaimed.
        let ttl: Duration = hasOpenStudio(planID: planID) ? .seconds(20) : .seconds(8)
        let cleanup = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ttl)
            guard !Task.isCancelled, let self, let stale = self.entries.removeValue(forKey: versionID) else { return }
            stale.preview.release()
        }
        entries[versionID] = Entry(preview: preview, cleanupTask: cleanup)
    }

    func claim(versionID: UUID) -> WebDesignVerifiedPreview? {
        guard let entry = entries.removeValue(forKey: versionID) else { return nil }
        entry.cleanupTask.cancel()
        return entry.preview
    }

    func releaseAll() {
        for (_, entry) in entries {
            entry.cleanupTask.cancel()
            entry.preview.release()
        }
        entries.removeAll()
    }
}

/// Loads a built candidate in a temporary `WKWebView`, validates HTTP & DOM rendering, and captures its snapshot.
@MainActor
enum WebDesignRenderVerifier {
    static func verify(
        candidate: WebDesignBuiltCandidate,
        captureSnapshot: Bool = true,
        verifyImages: Bool = false
    ) async throws -> WebDesignVerifiedPreview {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)

        // Mount into a temporary offscreen window so WebKit composites backing pixels for DOM layout and snapshots.
        let hostWindow = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1280, height: 800),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.alphaValue = 0
        hostWindow.contentView = webView
        hostWindow.orderBack(nil)
        defer {
            webView.removeFromSuperview()
            hostWindow.contentView = nil
            hostWindow.orderOut(nil)
            hostWindow.close()
        }

        let delegate = NavigationProbe(entryRoute: candidate.entryRoute)
        webView.navigationDelegate = delegate

        let url = candidate.server.url(for: candidate.entryRoute)
        do {
            try await withTaskCancellationHandler {
                try await delegate.load(url, in: webView)
            } onCancel: {
                Task { @MainActor in
                    webView.stopLoading()
                    delegate.cancel()
                }
            }
        } catch {
            webView.navigationDelegate = nil
            webView.stopLoading()
            throw error
        }

        // Wait briefly for hydration/layout using setTimeout (never throttled offscreen unlike requestAnimationFrame).
        try Task.checkCancellation()
        let domCheckScript = """
        await new Promise(resolve => setTimeout(resolve, 180));
        const title = document.title || '';
        const textLen = (document.body?.innerText || '').trim().length;
        const childCount = document.body?.children?.length || 0;
        const hasNextError = Boolean(document.getElementById('__next_error__') && textLen < 400 && /Application error|This page could not be found|Internal Server Error/i.test(document.body?.innerText || ''));
        const elements = [];
        for (const el of document.querySelectorAll('[data-rxcode-id]')) {
          const id = el.getAttribute('data-rxcode-id');
          if (!id) continue;
          const label = (el.getAttribute('aria-label') || el.getAttribute('title') || el.innerText || el.tagName || id).trim().replace(/\\s+/g, ' ').slice(0, 80);
          elements.push({ id, label });
        }
        return { title, textLen, childCount, hasNextError, elements };
        """

        let domResult = try? await webView.callAsyncJavaScript(domCheckScript, arguments: [:], in: nil, contentWorld: .defaultClient) as? [String: Any]
        if let hasNextError = domResult?["hasNextError"] as? Bool, hasNextError {
            webView.navigationDelegate = nil
            webView.stopLoading()
            throw WebDesignBuildError(stage: .renderVerification, message: "Entry page \(candidate.entryRoute) rendered a Next.js runtime error.")
        }
        let childCount = domResult?["childCount"] as? Int ?? 0
        let textLen = domResult?["textLen"] as? Int ?? 0
        if childCount == 0 && textLen == 0 {
            webView.navigationDelegate = nil
            webView.stopLoading()
            throw WebDesignBuildError(stage: .renderVerification, message: "Entry page \(candidate.entryRoute) rendered an empty document.")
        }

        if verifyImages {
            let check = """
            const images = Array.from(document.images);
            await Promise.race([
              Promise.allSettled(images.map(image => { image.loading = 'eager'; return image.decode(); })),
              new Promise(resolve => setTimeout(resolve, 8000))
            ]);
            return images.filter(image => !image.naturalWidth).slice(0, 5)
              .map(image => image.getAttribute('src') || image.alt || '(empty image)');
            """
            let missing = try await webView.callAsyncJavaScript(check, arguments: [:], in: nil, contentWorld: .defaultClient) as? [String] ?? []
            if !missing.isEmpty {
                throw WebDesignBuildError(stage: .renderVerification, message: "Preview images failed to load: " + missing.joined(separator: ", "))
            }
        }

        // Collect element IDs & labels from entry DOM + SSR HTML across all listed routes + source fallback.
        var routeElementIDs: [String: [String]] = [:]
        var elementLabels: [String: String] = [:]
        var entryIDs: [String] = []
        if let elements = domResult?["elements"] as? [[String: Any]] {
            for item in elements {
                guard let id = item["id"] as? String, !id.isEmpty else { continue }
                if !entryIDs.contains(id) { entryIDs.append(id) }
                if let label = item["label"] as? String, !label.isEmpty, elementLabels[id] == nil {
                    elementLabels[id] = label
                }
            }
        }
        routeElementIDs[candidate.entryRoute] = entryIDs

        // Also inspect SSR HTML for all other listed routes so element IDs across every page are recorded.
        let ssrRouteIDs = await collectSSRElementIDs(routes: candidate.routes, server: candidate.server)
        for (path, ids) in ssrRouteIDs {
            var existing = routeElementIDs[path] ?? []
            for id in ids where !existing.contains(id) {
                existing.append(id)
            }
            routeElementIDs[path] = existing
        }

        // Capture snapshot PNG of the rendered entry page with a bounded timeout.
        var snapshotPNG: Data?
        if captureSnapshot {
            let snapConfig = WKSnapshotConfiguration()
            snapConfig.rect = CGRect(x: 0, y: 0, width: 1280, height: 800)
            if let image = await Self.takeSnapshotWithTimeout(webView: webView, configuration: snapConfig, timeout: .seconds(10)) {
                snapshotPNG = Self.pngData(from: image)
            }
        }

        webView.navigationDelegate = nil
        return WebDesignVerifiedPreview(
            webView: webView,
            server: candidate.server,
            snapshotPNG: snapshotPNG,
            routeElementIDs: routeElementIDs,
            elementLabels: elementLabels
        )
    }

    private static func collectSSRElementIDs(
        routes: [WebDesignRoute],
        server: WebDesignPreviewServer
    ) async -> [String: [String]] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let regex = #/data-rxcode-id=["']([A-Za-z0-9._:-]+)["']/#
        var map: [String: [String]] = [:]
        for route in routes {
            guard let (data, response) = try? await session.data(from: server.url(for: route.path)),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { continue }
            let html = String(decoding: data, as: UTF8.self)
            var ids: [String] = []
            var seen = Set<String>()
            for match in html.matches(of: regex) {
                let id = String(match.1)
                if seen.insert(id).inserted { ids.append(id) }
            }
            map[route.path] = ids
        }
        return map
    }

    private static func takeSnapshotWithTimeout(
        webView: WKWebView,
        configuration: WKSnapshotConfiguration,
        timeout: Duration
    ) async -> NSImage? {
        await withCheckedContinuation { continuation in
            var resumed = false
            let timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                if !resumed {
                    resumed = true
                    continuation.resume(returning: nil)
                }
            }
            webView.takeSnapshot(with: configuration) { image, _ in
                timer.cancel()
                if !resumed {
                    resumed = true
                    continuation.resume(returning: image)
                }
            }
        }
    }

    private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor
    private final class NavigationProbe: NSObject, WKNavigationDelegate {
        let entryRoute: String
        private var continuation: CheckedContinuation<Void, Error>?
        private var timeoutTask: Task<Void, Never>?

        init(entryRoute: String) {
            self.entryRoute = entryRoute
        }

        func load(_ url: URL, in webView: WKWebView) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.continuation = cont
                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    self?.finish(.failure(WebDesignBuildError(stage: .renderVerification, message: "Timed out loading \(self?.entryRoute ?? "/").")))
                }
                webView.load(URLRequest(url: url))
            }
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private func finish(_ result: Result<Void, Error>) {
            timeoutTask?.cancel()
            timeoutTask = nil
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(with: result)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            if navigationResponse.isForMainFrame,
               let http = navigationResponse.response as? HTTPURLResponse,
               !(200..<400).contains(http.statusCode) {
                finish(.failure(WebDesignBuildError(
                    stage: .renderVerification,
                    message: "Entry page \(entryRoute) returned HTTP \(http.statusCode)."
                )))
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finish(.success(()))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finish(.failure(WebDesignBuildError(stage: .renderVerification, message: error.localizedDescription)))
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(.failure(WebDesignBuildError(stage: .renderVerification, message: error.localizedDescription)))
        }
    }
}

/// Per-studio controller owning one active verified Web preview and background verify-before-switch transitions.
@MainActor @Observable
final class WebDesignPreviewController: NSObject, WKNavigationDelegate {
    private(set) var displayedVersion: DesignVersion?
    private(set) var activeWebView: WKWebView?
    private(set) var currentPath: String = "/"
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    private(set) var loadingStatus: String?
    var previewError: String?
    var pageNavigationMessage: String?
    private(set) var failedVersionID: UUID?
    var pickedElement: WebPickedElement?

    @ObservationIgnored private var activeServer: WebDesignPreviewServer?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = UUID()
    @ObservationIgnored private var urlObservation: NSKeyValueObservation?
    @ObservationIgnored private var backObservation: NSKeyValueObservation?
    @ObservationIgnored private var forwardObservation: NSKeyValueObservation?
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var pendingVersionID: UUID?
    @ObservationIgnored private var pendingPage: (route: WebDesignRoute, navigation: WKNavigation)?

    var activePort: UInt16? { activeServer?.port }

    func show(version: DesignVersion, storageBaseURL: URL) {
        guard !isClosed, let web = version.web else { return }
        if displayedVersion?.id == version.id, activeServer?.isRunning == true, activeWebView != nil, previewError == nil {
            return
        }
        if pendingVersionID == version.id, loadTask != nil {
            return
        }

        loadTask?.cancel()
        let generation = UUID()
        loadGeneration = generation
        pendingVersionID = version.id
        previewError = nil
        failedVersionID = nil

        // Fast path: promote a freshly verified candidate preview handed off from build/publish.
        if let prepared = WebDesignPreparedRegistry.shared.claim(versionID: version.id) {
            promote(prepared, version: version)
            pendingVersionID = nil
            loadingStatus = nil
            return
        }

        loadingStatus = String(localized: "Opening v\(version.number)…")
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.loadGeneration == generation {
                    self.loadTask = nil
                    self.pendingVersionID = nil
                }
            }
            var candidateServer: WebDesignPreviewServer?
            do {
                let candidate = try await WebDesignBuilder.preparePublishedPreview(baseURL: storageBaseURL, metadata: web) { stage in
                    await MainActor.run {
                        guard !self.isClosed, self.loadGeneration == generation else { return }
                        self.loadingStatus = stage
                    }
                }
                candidateServer = candidate.server
                try Task.checkCancellation()
                guard !self.isClosed, self.loadGeneration == generation else {
                    candidate.server.stop(removeWorkingDirectory: true)
                    return
                }
                self.loadingStatus = String(localized: "Verifying v\(version.number)…")
                let verified = try await WebDesignRenderVerifier.verify(candidate: candidate, captureSnapshot: false)
                try Task.checkCancellation()
                guard !self.isClosed, self.loadGeneration == generation else {
                    verified.release()
                    return
                }
                candidateServer = nil
                self.promote(verified, version: version)
                self.loadingStatus = nil
            } catch {
                candidateServer?.stop(removeWorkingDirectory: true)
                guard !self.isClosed, self.loadGeneration == generation, !Task.isCancelled else { return }
                self.loadingStatus = nil
                self.failedVersionID = version.id
                self.previewError = error.localizedDescription
            }
        }
    }

    func promote(_ verified: WebDesignVerifiedPreview, version: DesignVersion) {
        guard !isClosed else {
            verified.release()
            return
        }
        detachObservers()
        let oldServer = activeServer
        let oldWebView = activeWebView

        activeServer = verified.server
        activeWebView = verified.webView
        displayedVersion = version
        currentPath = WebDesignRoute.normalizePath(verified.webView.url?.path ?? version.web?.entryRoute ?? "/")
        canGoBack = verified.webView.canGoBack
        canGoForward = verified.webView.canGoForward
        previewError = nil
        failedVersionID = nil
        pickedElement = nil
        pageNavigationMessage = nil
        pendingPage = nil

        verified.webView.navigationDelegate = self
        attachObservers(to: verified.webView)

        oldWebView?.navigationDelegate = nil
        oldWebView?.stopLoading()
        oldServer?.stop(removeWorkingDirectory: true)
    }

    func navigate(to route: WebDesignRoute) {
        guard let server = activeServer, let webView = activeWebView else { return }
        pageNavigationMessage = nil
        pendingPage = webView.load(URLRequest(url: server.url(for: route.path))).map { (route, $0) }
    }

    func goBack() {
        activeWebView?.goBack()
    }

    func goForward() {
        activeWebView?.goForward()
    }

    func reload() {
        activeWebView?.reload()
    }

    /// Inspect the DOM element under a view point in `activeWebView` for Web element commenting.
    func pickElement(at viewPoint: CGPoint, in webView: WKWebView, refineSelection: Bool = false) {
        guard activeWebView === webView, let version = displayedVersion, let web = version.web else { return }
        let pageURL = webView.url
        let y = webView.isFlipped ? viewPoint.y - webView.bounds.minY : webView.bounds.maxY - viewPoint.y
        let x = viewPoint.x - webView.bounds.minX
        Task { @MainActor [weak self] in
            guard let self else { return }
            let script = """
            const scale = Math.max(1, window.innerWidth) / Math.max(1, width);
            const cx = pointerX * scale;
            const cy = pointerY * scale;
            const selection = refineSelection ? window.getSelection() : null;
            const range = selection?.rangeCount && !selection.isCollapsed ? selection.getRangeAt(0) : null;
            const selectedText = range ? selection.toString().trim().slice(0, 2000) : '';
            const node = selectedText ? range.startContainer : null;
            const hit = (node?.nodeType === Node.ELEMENT_NODE ? node : node?.parentElement)
              || document.elementFromPoint(cx, cy);
            if (!hit) return null;
            const tagged = hit.closest('[data-rxcode-id]');
            const target = tagged || hit;
            const id = tagged ? tagged.getAttribute('data-rxcode-id') : ('page:' + (window.location.pathname || '/'));
            const label = (target.getAttribute?.('aria-label') || target.getAttribute?.('title') || target.innerText || target.tagName || id).trim().replace(/\\s+/g, ' ').slice(0, 80);
            const rect = selectedText ? range.getBoundingClientRect() : hit.getBoundingClientRect();
            const anchor = [rect.left / scale, rect.top / scale, rect.width / scale, rect.height / scale];
            return { id, label, selectedText, anchor, path: window.location.pathname || '/' };
            """
            guard let result = try? await webView.callAsyncJavaScript(
                script,
                arguments: ["width": webView.bounds.width, "pointerX": x, "pointerY": y, "refineSelection": refineSelection],
                in: nil,
                contentWorld: .defaultClient
            ) as? [String: Any],
                  self.activeWebView === webView, self.displayedVersion?.id == version.id, webView.url == pageURL,
                  let elementID = result["id"] as? String else { return }
            let rawPath = result["path"] as? String ?? self.currentPath
            let pagePath = WebDesignRoute.normalizePath(rawPath)
            let pageName = web.route(for: pagePath)?.name ?? pagePath
            let rawLabel = (result["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let label = rawLabel.isEmpty ? elementID : rawLabel
            let pointer = CGRect(x: x, y: y, width: 1, height: 1)
            let viewport = CGRect(origin: .zero, size: webView.bounds.size)
            var anchor = pointer
            if let bounds = result["anchor"] as? [Double], bounds.count == 4, bounds.allSatisfy(\.isFinite) {
                let visible = CGRect(x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3]).intersection(viewport)
                if !visible.isEmpty { anchor = visible }
            }
            self.pickedElement = WebPickedElement(
                versionID: version.id,
                pagePath: pagePath,
                pageName: pageName,
                elementID: elementID,
                elementLabel: label,
                selectedText: (result["selectedText"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                anchorRect: anchor
            )
        }
    }

    func shutdown() {
        isClosed = true
        loadGeneration = UUID()
        loadTask?.cancel()
        loadTask = nil
        pendingVersionID = nil
        pendingPage = nil
        detachObservers()
        activeWebView?.navigationDelegate = nil
        activeWebView?.stopLoading()
        activeWebView = nil
        activeServer?.stop(removeWorkingDirectory: true)
        activeServer = nil
    }

    deinit {
        loadTask?.cancel()
        activeServer?.stop(removeWorkingDirectory: true)
    }

    private func attachObservers(to webView: WKWebView) {
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeWebView === view, self.pendingPage == nil, let url = view.url else { return }
                self.syncPath(from: url)
            }
        }
        backObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in
                self?.canGoBack = view.canGoBack
            }
        }
        forwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in
                self?.canGoForward = view.canGoForward
            }
        }
    }

    private func detachObservers() {
        urlObservation?.invalidate()
        urlObservation = nil
        backObservation?.invalidate()
        backObservation = nil
        forwardObservation?.invalidate()
        forwardObservation = nil
    }

    private func syncPath(from url: URL) {
        if let port = activeServer?.port, url.host == "127.0.0.1", url.port == Int(port) {
            let path = WebDesignRoute.normalizePath(url.path)
            if currentPath != path { pageNavigationMessage = nil }
            currentPath = path
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard activeWebView === webView else { return }
        if let url = webView.url { syncPath(from: url) }
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard activeWebView === webView else { return }
        if let url = webView.url { syncPath(from: url) }
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        guard let page = pendingPage, page.navigation === navigation else { return }
        pendingPage = nil
        if currentPath != page.route.path {
            pageNavigationMessage = String(localized: "\(page.route.name) redirected to \(currentPath). Try opening it from the site preview.")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard let page = pendingPage, page.navigation === navigation else { return }
        pendingPage = nil
        let failure = error as NSError
        guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
        pageNavigationMessage = String(localized: "Could not open \(page.route.name). \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // Keep preview navigation constrained to its own loopback server (plus about:blank).
        guard let url = navigationAction.request.url else { return .allow }
        if url.scheme == "about" { return .allow }
        if let port = activeServer?.port, url.host == "127.0.0.1", url.port == Int(port) {
            return .allow
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            return .cancel
        }
        return .allow
    }
}
