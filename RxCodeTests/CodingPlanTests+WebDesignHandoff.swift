import XCTest
import SwiftUI
import WebKit
import RxCodeChatKit
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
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
}
