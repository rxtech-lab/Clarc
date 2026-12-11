import XCTest
import SwiftUI
import WebKit
import RxCodeChatKit
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    // MARK: - Web Design Pipeline, Reproducibility, Comments & Verified Handoff

    func testWebWorkspaceAndImageContract() throws {
        let site = repo.appending(path: "website")
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try "<h1>Existing site</h1>".write(to: site.appending(path: "index.html"), atomically: true, encoding: .utf8)
        let logo = site.appending(path: "logo.svg")
        try "<svg/>".write(to: logo, atomically: true, encoding: .utf8)
        XCTAssertTrue(WebDesignWorkspace.websiteContext(cwd: repo.path).contains("<h1>Existing site</h1>"))
        XCTAssertEqual(try WebDesignWorkspace.projectImage("website/logo.svg", cwd: repo.path), logo.resolvingSymlinksInPath())
        XCTAssertThrowsError(try WebDesignWorkspace.projectImage("../logo.svg", cwd: repo.path))
        var payload = makeWebPayload(title: "Site", routes: [.init(name: "Home", path: "/")], files: [:])
        payload.images = [.init(path: "public/logo.svg", projectPath: "website/logo.svg"),
                          .init(path: "public/hero.png", prompt: "A mountain at dawn")]
        XCTAssertNoThrow(try payload.validate())
        payload.images?.append(.init(path: "public/hero.png", prompt: "Duplicate"))
        XCTAssertThrowsError(try payload.validate())
        payload.images = [.init(path: "src/hero.png", prompt: "Outside public")]
        XCTAssertThrowsError(try payload.validate())
    }

    func testWebRefinementReusesSavedImageWhenProjectImportIsMissing() throws {
        let projectRoot = repo.appending(path: "project")
        let base = repo.appending(path: "selected-version")
        let source = "website/public/workspace-hub.png"
        let existingImage = base.appending(path: "public/workspace-hub.png")
        let projectImage = projectRoot.appending(path: source)
        for directory in [projectImage.deletingLastPathComponent(), existingImage.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let savedBytes = Data([1, 2, 3])
        try savedBytes.write(to: existingImage)
        let assets: [WebDesignCandidatePayload.ImageAsset] = [
            .init(path: "public/workspace-hub.png", projectPath: source),
            .init(path: "public/new-section.png", prompt: "A new visual")
        ]
        XCTAssertEqual(try WebDesignWorkspace.importImages(assets, cwd: projectRoot.path, baseSourceFolder: base),
                       ["public/workspace-hub.png": savedBytes])
        XCTAssertThrowsError(try WebDesignWorkspace.importImages(assets, cwd: projectRoot.path, baseSourceFolder: nil))
        XCTAssertThrowsError(try WebDesignWorkspace.projectImage("website/public/../workspace-hub.png",
                                                                 cwd: projectRoot.path, baseSourceFolder: base))
        let escapedImage = base.appending(path: "public/escape.png")
        try FileManager.default.createSymbolicLink(at: escapedImage, withDestinationURL: repo.appending(path: "outside.png"))
        try savedBytes.write(to: repo.appending(path: "outside.png"))
        XCTAssertThrowsError(try WebDesignWorkspace.projectImage("website/public/escape.png",
                                                                 cwd: projectRoot.path, baseSourceFolder: base))

        let projectBytes = Data([4, 5, 6])
        try projectBytes.write(to: projectImage)
        XCTAssertEqual(try WebDesignWorkspace.importImages(assets, cwd: projectRoot.path, baseSourceFolder: base),
                       ["public/workspace-hub.png": projectBytes])
    }

    func testWebRefinementMovesSubmittedCommentOutOfComposerUntilStopped() throws {
        let room = try savedDesignRoom(designPlatform: .web)
        let title = "Plan the big idea. Let your agents ship it."
        let metadata = WebDesignVersionMetadata(
            title: "Home", entryRoute: "/", routes: [.init(name: "Home", path: "/")],
            sourceFolderPath: repo.path, snapshotPath: nil, fileFingerprints: [:],
            dependencyVersions: [:], verifiedNodeVersion: "v22.19.0",
            routeElementIDs: ["/": ["hero-heading"]], elementLabels: ["hero-heading": title]
        )
        let version = try state.threadStore.saveWebDesignVersion(metadata: metadata, planID: room.plan.id)
        state.loadDesigns(room)
        let note = "“RxCode is the native macOS workspace for coding with AI agents.”\n\nShorten the supporting copy."
        let comment = DesignComment(planID: room.plan.id, versionID: version.id, screenID: "/",
                                    nodeID: "hero-heading", nodeLabel: title, text: note, source: .web)
        try state.addDesignComment(comment, room: room)
        let studio = DesignStudioView(room: room)
        XCTAssertEqual(studio.queuedComments.map(\.id), [comment.id])

        let request = "Simplify the hero section."
        state.reworkDesign(room: room, baseVersionID: version.id, commentIDs: [comment.id], message: request, cwd: repo.path)
        defer { state.stopDesign(room) }
        XCTAssertNotNil(room.designRunID)
        XCTAssertTrue(studio.queuedComments.isEmpty)
        let sent = try XCTUnwrap(room.plan.designChat?.last)
        XCTAssertEqual(sent.text, request)
        XCTAssertEqual(sent.items, [.init(id: comment.id, title: title, note: note)])
        XCTAssertEqual(try state.threadStore.designComments(planID: room.plan.id).first?.status, .open)

        if let path = ProcessInfo.processInfo.environment["RXCODE_STUDIO_REVIEW_PNG"] {
            state.reworkDesign(room: room, commentIDs: [], message: "Keep the call to action visible.", cwd: repo.path)
            let queued = try XCTUnwrap(room.designQueue.first)
            defer { state.removeQueuedDesign(queued.id, room: room) }
            let content = NSHostingView(rootView: studio
                .environment(state).environment(ChatBridge())
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .dark))
            content.appearance = NSAppearance(named: .darkAqua)
            content.frame.size = .init(width: 1150, height: 650)
            content.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let pixels = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try pixels.write(to: URL(fileURLWithPath: path), options: .atomic)
        }

        let next = DesignComment(planID: room.plan.id, versionID: version.id, screenID: "/",
                                 nodeID: "hero-heading", nodeLabel: title, text: "Keep the button visible.", source: .web)
        try state.addDesignComment(next, room: room)
        XCTAssertEqual(studio.queuedComments.map(\.id), [next.id])

        state.stopDesign(room)
        XCTAssertEqual(Set(studio.queuedComments.map(\.id)), [comment.id, next.id])
    }

    func testWebSelectionOpensRefinementForExactPhrase() async throws {
        _ = isolatedWebStoreRoot()
        let room = try savedDesignRoom(designPlatform: .web)
        try state.startDesignFromScratch(room: room, cwd: repo.path)
        await room.designTask?.value
        XCTAssertNil(room.designError)
        try state.appendStudioMessage(.init(isUser: true, text: "Keep the home page heading and refine its wording."), to: \.designChat, room: room)
        try state.appendStudioMessage(.init(isUser: false, text: "Select the phrase you want to refine.", toolCalls: [
            ToolCall(id: "read-home", name: "Read", input: ["file_path": .string("src/app/page.tsx")], result: "Untitled Web Design")
        ]), to: \.designChat, room: room)

        let studio = DesignStudioView(room: room)
        let controller = studio.webPreview
        let host = NSHostingController(rootView: studio.environment(state).environment(ChatBridge()))
        let window = NSWindow(contentViewController: host)
        window.title = "Design Studio"
        window.setContentSize(.init(width: 1240, height: 700))
        window.center()
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<100 where controller.activeWebView?.window == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        let web = try XCTUnwrap(controller.activeWebView)
        for _ in 0..<30 {
            host.view.layoutSubtreeIfNeeded()
            let width = try await web.callAsyncJavaScript("return window.innerWidth;", arguments: [:], in: nil, contentWorld: .defaultClient)
            if web.bounds.width > 1, (width as? Double ?? 0) > 1 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let point = try await web.callAsyncJavaScript("""
            const node = document.querySelector('h1').firstChild;
            const start = node.textContent.indexOf('Web Design');
            const range = document.createRange();
            range.setStart(node, start);
            range.setEnd(node, start + 'Web Design'.length);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            const rect = range.getBoundingClientRect();
            return [rect.x, rect.y, rect.width, rect.height, window.innerWidth];
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        let coordinates = try XCTUnwrap(point as? [Double])
        XCTAssertGreaterThan(coordinates[4], 0)
        let pointsPerCSSPixel = web.bounds.width / coordinates[4]
        let selectedRect = CGRect(x: coordinates[0] * pointsPerCSSPixel, y: coordinates[1] * pointsPerCSSPixel,
                                  width: coordinates[2] * pointsPerCSSPixel, height: coordinates[3] * pointsPerCSSPixel)
        let y = web.isFlipped ? selectedRect.midY : web.bounds.height - selectedRect.midY
        let location = web.convert(NSPoint(x: selectedRect.midX, y: y), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let overlay = try XCTUnwrap(web.superview?.subviews.last)
        let menu = try XCTUnwrap(overlay.menu(for: event))
        let index = menu.indexOfItem(withTitle: "Refine…")
        XCTAssertGreaterThanOrEqual(index, 0)
        guard index >= 0 else { return }
        menu.performActionForItem(at: index)
        for _ in 0..<30 where controller.pickedElement == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(controller.pickedElement?.elementID, "home-title")
        XCTAssertEqual(controller.pickedElement?.selectedText, "Web Design")
        let anchor = try XCTUnwrap(controller.pickedElement?.anchorRect)
        XCTAssertEqual(anchor.minX, selectedRect.minX, accuracy: 1)
        XCTAssertEqual(anchor.minY, selectedRect.minY, accuracy: 1)
        XCTAssertEqual(anchor.width, selectedRect.width, accuracy: 1)
        XCTAssertEqual(anchor.height, selectedRect.height, accuracy: 1)
        let content = host.view
        content.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        // WebKit composites the page in a separate process. Include its rendered layer in the window attachment.
        let pageImage = try await web.takeSnapshot(configuration: nil)
        var pageFrame = web.convert(web.bounds, to: content)
        if content.isFlipped { pageFrame.origin.y = content.bounds.height - pageFrame.maxY }
        var background = NSColor.windowBackgroundColor
        content.effectiveAppearance.performAsCurrentDrawingAppearance {
            background = background.usingColorSpace(.sRGB) ?? background
        }
        let snapshot = NSImage(size: content.bounds.size, flipped: false) { bounds in
            background.setFill()
            bounds.fill()
            bitmap.draw(in: bounds)
            pageImage.draw(in: pageFrame)
            return true
        }
        let tiff = try XCTUnwrap(snapshot.tiffRepresentation)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        if let path = ProcessInfo.processInfo.environment["RXCODE_STUDIO_REVIEW_PNG"] {
            try pixels.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        let screenshot = XCTAttachment(data: pixels,
                                      uniformTypeIdentifier: "public.png")
        screenshot.name = "Design Studio"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testWebUnavailableBunFailsDistinctlyAndRetryPreservesMode() async throws {
        executionTimeAllowance = 240
        _ = isolatedWebStoreRoot()
        defer {
            WebDesignToolchain.testOverridePath = nil
            WebDesignPreparedRegistry.shared.releaseAll()
        }

        // Start from Scratch can recover from a failed Bun preflight without calling the agent.
        WebDesignToolchain.testOverridePath = "unavailable"
        let scratchRoom = try savedDesignRoom()
        let speaker = backend(.codex)
        let acceptedScratch = try state.confirmDesignPlatform(.web, mode: .startFromScratch, room: scratchRoom, cwd: repo.path)
        XCTAssertTrue(acceptedScratch)
        await scratchRoom.designTask?.value
        XCTAssertTrue(scratchRoom.designVersions.isEmpty)
        XCTAssertEqual(scratchRoom.plan.designPlatform, .web)
        XCTAssertEqual(scratchRoom.lastDesignCreationMode, .startFromScratch)
        XCTAssertTrue(scratchRoom.designError?.contains(WebDesignBuildStage.runtimeDiscovery.rawValue) == true,
                      "Expected runtime discovery stage error, got: \(scratchRoom.designError ?? "nil")")

        WebDesignToolchain.testOverridePath = nil
        state.retryDesign(room: scratchRoom, cwd: repo.path)
        await scratchRoom.designTask?.value
        XCTAssertNil(scratchRoom.designError)
        let starterV1 = try XCTUnwrap(scratchRoom.designVersions.first)
        XCTAssertEqual(starterV1.platform, .web)
        let starterWeb = try XCTUnwrap(starterV1.web)
        XCTAssertEqual(starterWeb.entryRoute, "/")
        XCTAssertEqual(starterWeb.routes.map(\.path), ["/"])
        XCTAssertFalse(try XCTUnwrap(starterWeb.verifiedBunVersion).isEmpty)
        XCTAssertTrue(starterWeb.verifiedNodeVersion.isEmpty)
        XCTAssertNotNil(starterWeb.dependencyVersions["next"])
        let snapPath = try XCTUnwrap(starterWeb.snapshotPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapPath))
        let requestsAfterScratch = await speaker.receivedRequests
        XCTAssertEqual(requestsAfterScratch.count, 0, "Retrying Start from Scratch must not call the coding agent.")
        WebDesignPreparedRegistry.shared.releaseAll()

        // 2. Draft with Agent mode also fails with Runtime discovery before invoking the agent, then Retry drafts with agent.
        WebDesignToolchain.testOverridePath = "unavailable"
        let agentRoom = try savedDesignRoom()
        let acceptedAgent = try state.confirmDesignPlatform(.web, mode: .draftWithAgent, room: agentRoom, cwd: repo.path)
        XCTAssertTrue(acceptedAgent)
        await agentRoom.designTask?.value
        XCTAssertTrue(agentRoom.designVersions.isEmpty)
        XCTAssertEqual(agentRoom.lastDesignCreationMode, .draftWithAgent)
        XCTAssertTrue(agentRoom.designError?.contains(WebDesignBuildStage.runtimeDiscovery.rawValue) == true)
        let requestsWhileMissing = await speaker.receivedRequests
        XCTAssertEqual(requestsWhileMissing.count, 0, "Bun preflight should fail before calling the agent.")

        let designer = backend(.claudeCode)
        try state.setDesignModel(host, room: agentRoom)
        state.reasoningLevelsByProvider[.claudeCode] = .levels(["high"])
        try state.setDesignEffort("high", room: agentRoom)
        WebDesignToolchain.testOverridePath = nil
        let website = repo.appending(path: "website")
        try FileManager.default.createDirectory(at: website, withIntermediateDirectories: true)
        try "<h1>Local project heading</h1>".write(to: website.appending(path: "index.html"), atomically: true, encoding: .utf8)
        let logo = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"40\"><circle cx=\"20\" cy=\"20\" r=\"20\"/></svg>"
        try logo.write(to: website.appending(path: "logo.svg"), atomically: true, encoding: .utf8)
        var payload = makeWebPayload(
            title: "Retry Site",
            routes: [WebDesignRoute(name: "Home", path: "/")],
            files: [
                "src/app/page.tsx": """
                export default function HomePage() {
                  return (
                    <main className="min-h-screen p-8 bg-slate-950 text-white">
                      <img src="/logo.svg" alt="Brand" />
                      <h1 data-rxcode-id="retry-heading" className="text-3xl font-bold">Retry Succeeded</h1>
                    </main>
                  );
                }
                """
            ],
            reply: "Created retry site."
        )
        payload.images = [.init(path: "public/logo.svg", projectPath: "website/missing-logo.svg")]
        await answer(try fencedWeb(payload), using: designer)
        payload.images = [.init(path: "public/logo.svg", projectPath: "website/logo.svg")]
        await answer(try fencedWeb(payload), using: designer)
        state.retryDesign(room: agentRoom, cwd: repo.path)
        await agentRoom.designTask?.value
        XCTAssertNil(agentRoom.designError)
        XCTAssertEqual(agentRoom.designVersions.count, 1)
        XCTAssertEqual(agentRoom.designVersions.first?.web?.title, "Retry Site")
        let requestsAfterAgent = await designer.receivedRequests
        XCTAssertEqual(requestsAfterAgent.map(\.model), [host.id, host.id])
        XCTAssertEqual(requestsAfterAgent.map(\.effort), ["high", "high"])
        let hostRequests = await speaker.receivedRequests
        XCTAssertTrue(hostRequests.isEmpty)
        XCTAssertTrue(try XCTUnwrap(requestsAfterAgent.first).prompt.contains("Local project heading"))
        XCTAssertTrue(try XCTUnwrap(requestsAfterAgent.last).prompt.contains("Image 'website/missing-logo.svg' is unavailable."))
        let saved = try XCTUnwrap(agentRoom.designVersions.first?.web)
        XCTAssertNotNil(saved.fileFingerprints["public/logo.svg"])
        let publishedLogo = URL(fileURLWithPath: saved.sourceFolderPath).appending(path: "public/logo.svg")
        XCTAssertEqual(try String(contentsOf: publishedLogo, encoding: .utf8), logo)
    }

    func testWebMultiPageDraftBuildReproducibilityFailureIsolationAndRetry() async throws {
        executionTimeAllowance = 300
        _ = isolatedWebStoreRoot()
        defer { WebDesignPreparedRegistry.shared.releaseAll() }
        let room = try savedDesignRoom()
        let speaker = backend(.codex)

        let v1Payload = makeWebPayload(
            title: "Flowcy Launch Site",
            routes: [
                WebDesignRoute(name: "Home", path: "/"),
                WebDesignRoute(name: "Pricing", path: "/pricing")
            ],
            files: [
                "src/app/custom.css": """
                .launch-banner {
                  border: 1px solid rgba(148, 163, 184, 0.35);
                  background: linear-gradient(135deg, rgba(15, 23, 42, 0.92), rgba(30, 41, 59, 0.92));
                  border-radius: 16px;
                  padding: 20px;
                }
                """,
                "src/components/PricingToggle.tsx": """
                "use client";
                import { useState } from "react";
                export function PricingToggle() {
                  const [annual, setAnnual] = useState(true);
                  return (
                    <div data-rxcode-id="pricing-toggle" className="mt-4 flex items-center gap-3">
                      <button
                        type="button"
                        onClick={() => setAnnual((v) => !v)}
                        className="rounded-lg bg-sky-500 px-4 py-2 text-sm font-semibold text-white"
                      >
                        {annual ? "Annual Billing" : "Monthly Billing"}
                      </button>
                    </div>
                  );
                }
                """,
                "src/app/page.tsx": """
                import Link from "next/link";
                export default function HomePage() {
                  return (
                    <main className="min-h-screen bg-slate-950 p-10 text-slate-100">
                      <section className="launch-banner max-w-2xl">
                        <h1 data-rxcode-id="hero-title" className="text-4xl font-bold">Flowcy Launch</h1>
                        <p data-rxcode-id="promo-badge" className="mt-2 text-sky-300">Spring Release</p>
                        <Link href="/pricing" data-rxcode-id="hero-cta" className="mt-4 inline-block rounded-lg bg-sky-500 px-4 py-2 font-medium text-white">
                          See Pricing
                        </Link>
                      </section>
                    </main>
                  );
                }
                """,
                "src/app/pricing/page.tsx": """
                import Link from "next/link";
                import { PricingToggle } from "../../components/PricingToggle";
                export default function PricingPage() {
                  return (
                    <main className="min-h-screen bg-slate-950 p-10 text-slate-100">
                      <h1 data-rxcode-id="pricing-title" className="text-3xl font-bold">Simple Pricing</h1>
                      <PricingToggle />
                      <Link href="/" className="mt-6 inline-block text-sky-400 underline">Back Home</Link>
                    </main>
                  );
                }
                """
            ],
            reply: "Drafted Home and Pricing."
        )
        await answer(try fencedWeb(v1Payload), using: speaker)
        _ = try state.confirmDesignPlatform(.web, mode: .draftWithAgent, room: room, cwd: repo.path)
        await room.designTask?.value

        XCTAssertNil(room.designError)
        let v1 = try XCTUnwrap(room.designVersions.first)
        let web1 = try XCTUnwrap(v1.web)
        XCTAssertEqual(web1.routes.map(\.path), ["/", "/pricing"])
        XCTAssertFalse(web1.fileFingerprints.isEmpty)
        XCTAssertTrue(web1.fileFingerprints.keys.allSatisfy { !$0.hasPrefix("node_modules/") && !$0.hasPrefix(".next/") })
        XCTAssertNotNil(web1.dependencyVersions["next"])
        XCTAssertNotNil(web1.dependencyVersions["tailwindcss"])
        XCTAssertNotNil(web1.dependencyVersions["typescript"])
        XCTAssertFalse(try XCTUnwrap(web1.verifiedBunVersion).isEmpty)
        let v1SourceURL = URL(fileURLWithPath: web1.sourceFolderPath, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1SourceURL.appending(path: "node_modules").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1SourceURL.appending(path: ".next").path))
        XCTAssertNoThrow(try WebDesignFingerprints.verify(expected: web1.fileFingerprints, in: v1SourceURL, versionNumber: v1.number))
        let snap1 = try XCTUnwrap(web1.snapshotPath)
        XCTAssertGreaterThan(try Data(contentsOf: URL(fileURLWithPath: snap1)).count, 100)

        // Completion Check 2: Reproducibility outside RxCode from the immutable v1 folder.
        let cleanCopy = repo.appending(path: "CleanExternalCopy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try WebDesignFingerprints.copyCleanSource(from: v1SourceURL, to: cleanCopy)
        let toolchain = try await WebDesignToolchain.discover()
        let buildEnv = toolchain.environment
        let ciOut = try await WebDesignProcess.run(executable: toolchain.bunPath, arguments: ["install", "--frozen-lockfile"], cwd: cleanCopy, environment: buildEnv)
        XCTAssertEqual(ciOut.exitCode, 0, ciOut.combinedOutput)
        let tcOut = try await WebDesignProcess.run(executable: toolchain.bunPath, arguments: ["--bun", "run", "typecheck"], cwd: cleanCopy, environment: buildEnv)
        XCTAssertEqual(tcOut.exitCode, 0, tcOut.combinedOutput)
        let buildOut = try await WebDesignProcess.run(executable: toolchain.bunPath, arguments: ["--bun", "run", "build"], cwd: cleanCopy, environment: buildEnv)
        XCTAssertEqual(buildOut.exitCode, 0, buildOut.combinedOutput)
        let externalServer = try await WebDesignPreviewServer.start(workingDirectory: cleanCopy, toolchain: toolchain, entryRoute: "/")
        defer { externalServer.stop(removeWorkingDirectory: true) }
        for path in ["/", "/pricing"] {
            let (data, response) = try await URLSession.shared.data(from: externalServer.url(for: path))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let html = String(decoding: data, as: UTF8.self)
            if path == "/" {
                XCTAssertTrue(html.contains("launch-banner") && html.contains("Flowcy Launch"))
            } else {
                XCTAssertTrue(html.contains("Simple Pricing") && html.contains("Annual Billing"))
            }
        }
        // Original immutable v1 folder remains untouched and fingerprint-clean.
        XCTAssertNoThrow(try WebDesignFingerprints.verify(expected: web1.fileFingerprints, in: v1SourceURL, versionNumber: v1.number))

        // Failure isolation 1: TypeScript error reports Type check stage, preserves v1 & approval, then Retry publishes v2.
        try state.approveDesign(v1.id, room: room)
        let brokenTSPayload = makeWebPayload(
            title: "Flowcy Launch Site",
            routes: web1.routes,
            files: [
                "src/app/page.tsx": """
                export default function HomePage() {
                  const broken: number = "not-a-number";
                  return <main>{broken}</main>;
                }
                """
            ],
            reply: "Broke TS."
        )
        await answer(try fencedWeb(brokenTSPayload), using: speaker)
        state.reworkDesign(room: room, baseVersionID: v1.id, commentIDs: [], message: "Polish hero", cwd: repo.path)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 1)
        XCTAssertEqual(room.plan.approvedDesignVersionID, v1.id)
        XCTAssertTrue(room.designError?.contains(WebDesignBuildStage.typecheck.rawValue) == true,
                      "Expected Type check error, got: \(room.designError ?? "nil")")

        // Retry with fixed v2 payload succeeds and clears approval.
        let fixedV2Payload = makeWebPayload(
            title: "Flowcy Launch Site v2",
            routes: web1.routes,
            files: [
                "src/app/page.tsx": """
                import Link from "next/link";
                export default function HomePage() {
                  return (
                    <main className="min-h-screen bg-slate-950 p-10 text-slate-100">
                      <section className="launch-banner max-w-2xl">
                        <h1 data-rxcode-id="hero-title" className="text-4xl font-bold text-amber-300">Flowcy Launch Polished</h1>
                        <Link href="/pricing" data-rxcode-id="hero-cta" className="mt-4 inline-block rounded-lg bg-amber-500 px-4 py-2 font-medium text-slate-950">
                          Explore Pricing
                        </Link>
                      </section>
                    </main>
                  );
                }
                """
            ],
            reply: "Polished hero styling."
        )
        await answer(try fencedWeb(fixedV2Payload), using: speaker)
        state.retryDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        XCTAssertNil(room.designError)
        XCTAssertEqual(room.designVersions.count, 2)
        XCTAssertNil(room.plan.approvedDesignVersionID, "Publishing v2 must clear stale v1 approval.")

        // Failure isolation 2: Buildable candidate whose entry route returns HTTP 500 fails at Route verification and preserves v2.
        let http500Payload = makeWebPayload(
            title: "Broken Runtime",
            routes: [WebDesignRoute(name: "Home", path: "/")],
            files: [
                "src/app/page.tsx": """
                export const dynamic = "force-dynamic";
                export default function HomePage(): never {
                  throw new Error("Intentional HTTP 500 failure");
                }
                """
            ],
            reply: "Throws at runtime."
        )
        await answer(try fencedWeb(http500Payload), using: speaker)
        state.reworkDesign(room: room, baseVersionID: room.designVersions.last?.id, commentIDs: [], message: "Break runtime", cwd: repo.path)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 2)
        XCTAssertTrue(room.designError?.contains(WebDesignBuildStage.routeVerification.rawValue) == true
                      || room.designError?.contains(WebDesignBuildStage.serverStart.rawValue) == true,
                      "Expected route verification/server error for HTTP 500, got: \(room.designError ?? "nil")")
    }

    func testWebSelectedVersionRefinementCommentsOrphaningHandoffTamperAndRetention() async throws {
        executionTimeAllowance = 240
        let root = isolatedWebStoreRoot()
        defer { WebDesignPreparedRegistry.shared.releaseAll() }
        let room = try savedDesignRoom()
        let speaker = backend(.codex)

        // Create v1 with hero-cta and promo-badge
        let v1Payload = makeWebPayload(
            title: "Storefront v1",
            routes: [WebDesignRoute(name: "Home", path: "/")],
            files: [
                "src/app/page.tsx": """
                export default function HomePage() {
                  return (
                    <main className="p-8 bg-slate-950 text-white">
                      <h1 data-rxcode-id="hero-cta" className="text-3xl font-bold">Original Headline V1</h1>
                      <span data-rxcode-id="promo-badge" className="text-sm text-emerald-400">Limited Offer</span>
                    </main>
                  );
                }
                """
            ],
            reply: "Built v1."
        )
        await answer(try fencedWeb(v1Payload), using: speaker)
        _ = try state.confirmDesignPlatform(.web, mode: .draftWithAgent, room: room, cwd: repo.path)
        await room.designTask?.value
        let v1 = try XCTUnwrap(room.designVersions.first)
        let web1 = try XCTUnwrap(v1.web)

        // Add Web comments on v1 targeting hero-cta and promo-badge.
        let keepComment = DesignComment(
            planID: room.plan.id,
            versionID: v1.id,
            screenID: "/",
            nodeID: "hero-cta",
            nodeLabel: "Original Headline V1",
            text: "Make the CTA bolder",
            source: .web,
            originVersionNumber: 1,
            originPagePath: "/",
            originPageName: "Home"
        )
        let removedComment = DesignComment(
            planID: room.plan.id,
            versionID: v1.id,
            screenID: "/",
            nodeID: "promo-badge",
            nodeLabel: "Limited Offer",
            text: "Keep promo text concise",
            source: .web,
            originVersionNumber: 1,
            originPagePath: "/",
            originPageName: "Home"
        )
        try state.addDesignComment(keepComment, room: room)
        try state.addDesignComment(removedComment, room: room)

        // Publish v2 that styles hero-cta (keeping data-rxcode-id="hero-cta") and removes promo-badge.
        let v2Payload = makeWebPayload(
            title: "Storefront v2",
            routes: [WebDesignRoute(name: "Home", path: "/")],
            files: [
                "src/app/page.tsx": """
                export default function HomePage() {
                  return (
                    <main className="p-8 bg-indigo-950 text-white">
                      <h1 data-rxcode-id="hero-cta" className="text-4xl font-extrabold text-sky-300">Restyled Headline V2</h1>
                    </main>
                  );
                }
                """
            ],
            reply: "Restyled hero and removed promo badge."
        )
        await answer(try fencedWeb(v2Payload), using: speaker)
        state.reworkDesign(room: room, baseVersionID: v1.id, commentIDs: [], message: "Restyle v2", cwd: repo.path)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 2)

        // Check comment carry-forward & orphaning on v2.
        let commentsAfterV2 = try state.threadStore.designComments(planID: room.plan.id)
        let kept = try XCTUnwrap(commentsAfterV2.first(where: { $0.id == keepComment.id }))
        let orphaned = try XCTUnwrap(commentsAfterV2.first(where: { $0.id == removedComment.id }))
        XCTAssertEqual(kept.status, .open, "Styled target with preserved data-rxcode-id must stay active.")
        XCTAssertEqual(orphaned.status, .orphaned, "Removed target must be retained as orphaned.")
        XCTAssertEqual(orphaned.originVersionNumber, 1)
        XCTAssertEqual(orphaned.originPagePath, "/")
        XCTAssertEqual(orphaned.originPageName, "Home")

        // Refine from SELECTED version v1 (not v2) and verify the prompt sends v1's source!
        let v3Payload = makeWebPayload(
            title: "Storefront v3 from v1",
            routes: [WebDesignRoute(name: "Home", path: "/")],
            files: [
                "src/app/page.tsx": """
                export default function HomePage() {
                  return (
                    <main className="p-8 bg-slate-950 text-white">
                      <h1 data-rxcode-id="hero-cta" className="text-3xl font-bold">Original Headline V1 Refined</h1>
                    </main>
                  );
                }
                """
            ],
            reply: "Refined from v1."
        )
        await answer(try fencedWeb(v3Payload), using: speaker)
        state.reworkDesign(room: room, baseVersionID: v1.id, commentIDs: [], message: "Branch from v1", cwd: repo.path)
        await room.designTask?.value
        let reworkRequests = await speaker.receivedRequests
        let v3Prompt = try XCTUnwrap(reworkRequests.last?.prompt)
        XCTAssertTrue(v3Prompt.contains("Original Headline V1"), "Refining v1 must copy v1 source, not v2.")
        XCTAssertFalse(v3Prompt.contains("Restyled Headline V2"))

        // Approve v1 and start implementation: verify prompt metadata + snapshot attachment.
        try state.approveDesign(v1.id, room: room)
        let planVersion = try XCTUnwrap(room.plan.versions.last)
        window.currentSessionId = room.plan.id.uuidString
        let implSessionID = UUID().uuidString
        await speaker.enqueueScript([.systemInit(sessionId: implSessionID), .assistantText("Done"), .result(sessionId: implSessionID)], forCwd: repo.path)
        let started = await state.implementCodingPlan(room, versionID: planVersion.id, model: planner, in: window)
        XCTAssertNotNil(started)
        if let initialKey = window.currentSessionId {
            await state.sessionStates[initialKey]?.streamTask?.value
        }
        let implKey = try XCTUnwrap(window.currentSessionId)

        let handoffRequests = await speaker.receivedRequests
        let handoffReq = try XCTUnwrap(handoffRequests.last)
        XCTAssertTrue(handoffReq.prompt.contains("## Approved Web design v1"))
        XCTAssertTrue(handoffReq.prompt.contains(web1.sourceFolderPath))
        XCTAssertTrue(handoffReq.prompt.contains("- Entry page: `/`"))
        let bunVersion = try XCTUnwrap(web1.verifiedBunVersion)
        XCTAssertTrue(handoffReq.prompt.contains("- Verification runtime: `Bun \(bunVersion)`"))
        XCTAssertTrue(handoffReq.prompt.contains("### Locked dependency versions (package-lock.json)"))
        XCTAssertTrue(handoffReq.prompt.contains("Make the CTA bolder"))
        XCTAssertTrue(handoffReq.prompt.contains("Apply all implementation edits exclusively inside the target project"))
        let v1SnapshotPath = try XCTUnwrap(web1.snapshotPath)
        let implMessage = state.sessionStates[implKey]?.messages.first(where: { $0.role == .user })
        XCTAssertTrue(implMessage?.attachmentPaths.contains(where: { $0.path == v1SnapshotPath }) == true
                      || handoffReq.prompt.contains(v1SnapshotPath),
                      "Approved Web snapshot must be attached to implementation handoff.")

        // Linked-thread retention: deleting planning thread retains v1 row + immutable source & snapshot while implementation thread exists!
        state.threadStore.delete(id: room.plan.id.uuidString)
        XCTAssertNotNil(try state.threadStore.designVersion(id: v1.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: web1.sourceFolderPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v1SnapshotPath))

        // Deleting the last owning implementation thread removes v1 row AND permanent Web artifacts on disk.
        state.threadStore.delete(id: implKey)
        XCTAssertNil(try state.threadStore.designVersion(id: v1.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: web1.sourceFolderPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1SnapshotPath))

        // Tamper detection blocks implementation launch cleanly.
        let tamperRoom = try savedDesignRoom()
        await answer(try fencedWeb(v1Payload), using: speaker)
        _ = try state.confirmDesignPlatform(.web, mode: .draftWithAgent, room: tamperRoom, cwd: repo.path)
        await tamperRoom.designTask?.value
        let tamperV1 = try XCTUnwrap(tamperRoom.designVersions.first)
        let tamperWeb = try XCTUnwrap(tamperV1.web)
        try state.approveDesign(tamperV1.id, room: tamperRoom)
        let tamperedPage = URL(fileURLWithPath: tamperWeb.sourceFolderPath).appending(path: "src/app/page.tsx")
        try "// tampered".write(to: tamperedPage, atomically: true, encoding: .utf8)

        window.currentSessionId = tamperRoom.plan.id.uuidString
        let tamperVersion = try XCTUnwrap(tamperRoom.plan.versions.last)
        let blocked = await state.implementCodingPlan(tamperRoom, versionID: tamperVersion.id, model: planner, in: window)
        XCTAssertNil(blocked)
        XCTAssertEqual(window.currentSessionId, tamperRoom.plan.id.uuidString)
        XCTAssertTrue(tamperRoom.plan.lastError?.contains("fingerprint") == true,
                      "Expected fingerprint mismatch error, got: \(tamperRoom.plan.lastError ?? "nil")")

        // Cleanup abandoned temp dirs test.
        let abandonedCandidate = WebDesignStorage.candidatesRoot(baseURL: root).appending(path: "stale-candidate", directoryHint: .isDirectory)
        let abandonedPreview = WebDesignStorage.previewsRoot(baseURL: root).appending(path: "stale-preview", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: abandonedCandidate, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: abandonedPreview, withIntermediateDirectories: true)
        WebDesignStorage.recoverAbandonedTemporaryDirectories(baseURL: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedCandidate.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedPreview.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tamperWeb.sourceFolderPath), "Recovery must never delete Published versions.")
    }

    func testWebSidebarReportsRedirectAndOpensDirectPage() async throws {
        let root = isolatedWebStoreRoot()
        let source = root.appending(path: "route-fixture", directoryHint: .isDirectory)
        try WebDesignFingerprints.copyCleanSource(from: WebDesignTemplate.resolveDirectory(), to: source)
        let dashboard = WebDesignRoute(name: "Dashboard", path: "/dashboard")
        let details = WebDesignRoute(name: "Details", path: "/details")
        for (route, contents) in [
            (dashboard, "import { redirect } from 'next/navigation'; export default function Page() { redirect('/'); }"),
            (details, "export default function Page() { return <h1>Details page</h1>; }")
        ] {
            let directory = source.appending(path: "src/app" + route.path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try contents.write(to: directory.appending(path: "page.tsx"), atomically: true, encoding: .utf8)
        }
        let routes = [WebDesignRoute(name: "Home", path: "/"), dashboard, details]
        let metadata = WebDesignVersionMetadata(
            title: "Route Fixture", entryRoute: "/", routes: routes,
            sourceFolderPath: source.path, snapshotPath: nil, fileFingerprints: [:],
            dependencyVersions: [:], verifiedNodeVersion: "", routeElementIDs: [:], elementLabels: [:]
        )
        let candidate = try await WebDesignBuilder.preparePublishedPreview(baseURL: root, metadata: metadata)
        defer { candidate.server.stop() }
        try await WebDesignBuilder.verifyRoutes([routes[0], details], entryRoute: "/", server: candidate.server)
        do {
            try await WebDesignBuilder.verifyRoutes(routes, entryRoute: "/", server: candidate.server)
            XCTFail("Publishing should reject a listed page that redirects to Home.")
        } catch let error as WebDesignBuildError {
            XCTAssertEqual(error.stage, .routeVerification)
            XCTAssertTrue(error.localizedDescription.contains("/dashboard redirects to /"))
        }

        let version = DesignVersion(id: UUID(), planID: UUID(), number: 1, createdAt: Date(),
                                    platform: .web, mock: nil, data: Data(), web: metadata)
        let controller = WebDesignPreviewController()
        defer { controller.shutdown() }
        let verified = try await WebDesignRenderVerifier.verify(candidate: candidate, captureSnapshot: false)
        controller.promote(verified, version: version)

        controller.navigate(to: dashboard)
        XCTAssertEqual(controller.currentPath, "/")
        for _ in 0..<100 where controller.pageNavigationMessage == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(controller.currentPath, "/")
        XCTAssertTrue(try XCTUnwrap(controller.pageNavigationMessage).contains("Dashboard redirected to /"))

        controller.navigate(to: details)
        for _ in 0..<100 where controller.currentPath != details.path {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(controller.currentPath, details.path)
        XCTAssertNil(controller.pageNavigationMessage)
    }

    func testWebConcurrentPreviewControllersIsolatePortsAndCleanup() async throws {
        executionTimeAllowance = 240
        let root = isolatedWebStoreRoot()
        defer { WebDesignPreparedRegistry.shared.releaseAll() }
        let room = try savedDesignRoom()
        _ = try state.confirmDesignPlatform(.web, mode: .startFromScratch, room: room, cwd: repo.path)
        await room.designTask?.value
        let v1 = try XCTUnwrap(room.designVersions.first)
        WebDesignPreparedRegistry.shared.releaseAll()

        let controllerA = WebDesignPreviewController()
        let controllerB = WebDesignPreviewController()
        defer {
            controllerA.shutdown()
            controllerB.shutdown()
        }

        controllerA.show(version: v1, storageBaseURL: root)
        controllerB.show(version: v1, storageBaseURL: root)

        let deadline = Date().addingTimeInterval(60)
        while (controllerA.displayedVersion == nil || controllerB.displayedVersion == nil) && Date() < deadline {
            if let errA = controllerA.previewError { XCTFail("Controller A failed: \(errA)"); break }
            if let errB = controllerB.previewError { XCTFail("Controller B failed: \(errB)"); break }
            try await Task.sleep(for: .milliseconds(250))
        }

        let portA = try XCTUnwrap(controllerA.activePort)
        let portB = try XCTUnwrap(controllerB.activePort)
        XCTAssertNotEqual(portA, portB, "Two concurrent Web Design Studio windows must use distinct loopback ports.")

        // Closing Studio A stops A's server while leaving Studio B healthy and serving.
        controllerA.shutdown()
        XCTAssertNil(controllerA.activePort)
        XCTAssertEqual(controllerB.activePort, portB)
        let (_, responseB) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(portB)/")!)
        XCTAssertEqual((responseB as? HTTPURLResponse)?.statusCode, 200)
        controllerB.reload()
    }
}
