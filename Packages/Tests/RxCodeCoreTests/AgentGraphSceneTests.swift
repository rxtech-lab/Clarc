import CoreGraphics
import Foundation
import simd
import XCTest
@testable import RxCodeCore

final class AgentGraphSceneTests: XCTestCase {
    func testGlobeLayoutPlacesEntitiesOnUnitSphereDeterministically() {
        let ids = (0..<6).map { _ in UUID() }
        let edges = [(source: ids[0], target: ids[1]), (source: ids[1], target: ids[2]), (source: ids[2], target: ids[3])]

        let first = AgentGraphLayout.positions(nodeIDs: ids, edges: edges, mode: .globe)
        let second = AgentGraphLayout.positions(nodeIDs: ids, edges: edges, mode: .globe)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, ids.count)
        for id in ids {
            let point = try! XCTUnwrap(first[id])
            XCTAssertEqual(simd_length(point), 1.0, accuracy: 1e-6)
        }
    }

    func testPlaneLayoutKeepsZeroZAndRefinementPreservesUnchangedNodes() {
        let ids = (0..<4).map { _ in UUID() }
        let edges = [(source: ids[0], target: ids[1])]

        let initial = AgentGraphLayout.positions(nodeIDs: ids, edges: edges, mode: .plane)
        for id in ids {
            XCTAssertEqual(initial[id]?.z ?? 1, 0, accuracy: 1e-9)
        }

        // Passing the same node IDs keeps positions identical without reshuffling.
        let unchanged = AgentGraphLayout.positions(nodeIDs: ids, edges: edges, mode: .plane, previous: initial)
        XCTAssertEqual(unchanged, initial)
    }

    func testCameraFocusBringsGlobePointToFrontAndZoomClamps() {
        let size = CGSize(width: 800, height: 600)
        var camera = AgentGraphCamera(mode: .globe)
        let target = simd_normalize(SIMD3<Double>(0.4, 0.5, -0.7))

        camera = camera.focused(on: target, zoom: 2.2, in: size)
        let projection = camera.project(target, in: size)
        XCTAssertEqual(projection.depth, 1.0, accuracy: 1e-5)
        XCTAssertEqual(projection.point.x, size.width / 2, accuracy: 1e-4)
        XCTAssertEqual(projection.point.y, size.height / 2, accuracy: 1e-4)

        XCTAssertEqual(camera.zoomed(by: 100).zoom, AgentGraphCamera.maxZoom, accuracy: 1e-9)
        XCTAssertEqual(camera.zoomed(by: 0.001).zoom, AgentGraphCamera.minZoom, accuracy: 1e-9)
    }

    func testHitTestPrefersNearerEntityAndFallsBackToRelationship() {
        let front = UUID()
        let back = UUID()
        let right = UUID()
        let edgeID = UUID()
        let edges = [AgentGraphEdgeDescriptor(id: edgeID, source: front, target: right)]
        let positions: [UUID: SIMD3<Double>] = [
            front: SIMD3(0, 0, 1),
            back: SIMD3(0, 0, -1),
            right: SIMD3(1, 0, 0),
        ]
        let camera = AgentGraphCamera(mode: .globe)
        let visibility = AgentGraphVisibility(edges: edges, selection: nil)
        let size = CGSize(width: 600, height: 600)

        let centerPoint = camera.project(positions[front]!, in: size).point
        let hitCenter = AgentGraphHitTest.element(
            at: centerPoint,
            entityIDs: [back, front, right],
            edges: edges,
            positions: positions,
            camera: camera,
            visibility: visibility,
            size: size
        )
        XCTAssertEqual(hitCenter, .entity(front))

        let frontScreen = camera.project(positions[front]!, in: size).point
        let rightScreen = camera.project(positions[right]!, in: size).point
        let midpoint = CGPoint(x: (frontScreen.x + rightScreen.x) / 2, y: (frontScreen.y + rightScreen.y) / 2)
        let hitEdge = AgentGraphHitTest.element(
            at: midpoint,
            entityIDs: [back, front, right],
            edges: edges,
            positions: positions,
            camera: camera,
            visibility: visibility,
            size: size
        )
        XCTAssertEqual(hitEdge, .relationship(edgeID))
    }

    func testVisibilityIsolateKeepsSelectedEdgeEndpointsVisible() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let edgeAB = UUID()
        let edges = [AgentGraphEdgeDescriptor(id: edgeAB, source: a, target: b)]
        let selection = AgentGraphSelection(mode: .isolate, entityIDs: [], relationshipIDs: [edgeAB], query: "depends")
        let visibility = AgentGraphVisibility(edges: edges, selection: selection)

        XCTAssertTrue(visibility.shows(relationship: edgeAB))
        XCTAssertTrue(visibility.shows(entity: a))
        XCTAssertTrue(visibility.shows(entity: b))
        XCTAssertFalse(visibility.shows(entity: c))
    }
}
