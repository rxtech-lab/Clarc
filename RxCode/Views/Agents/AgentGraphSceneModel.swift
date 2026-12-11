import RxCodeCore
import simd
import SwiftUI

/// Stable vibrant color per entity using FNV-1a (consistent across launches and renames).
enum AgentGraphPalette {
    private static let colors: [Color] = [
        .blue, .orange, .green, .pink, .purple, .teal, .red, .indigo, .mint, .brown
    ]

    static func color(for entity: AgentMemoryGraph.Entity) -> Color {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in entity.id.uuidString.lowercased().utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return colors[Int(hash % UInt64(colors.count))]
    }
}

/// Drives layout, camera animation, auto-rotation, and filter visibility for an agent memory graph.
@Observable
final class AgentGraphSceneModel {
    private(set) var graph = AgentMemoryGraph()
    var mode: AgentGraphViewMode = .globe {
        didSet {
            guard oldValue != mode else { return }
            stopCamera()
            camera = AgentGraphCamera(mode: mode)
            positions = [:]
            isLaidOut = false
            scheduleLayout()
        }
    }
    var camera = AgentGraphCamera(mode: .globe)
    var autoRotate = true
    var inspected: AgentGraphElementRef?
    private(set) var selection: AgentGraphSelection?
    private(set) var visibility = AgentGraphVisibility()
    private(set) var positions: [UUID: SIMD3<Double>] = [:]
    private(set) var isLaidOut = false

    private var layoutTask: Task<Void, Never>?
    private var cameraTask: Task<Void, Never>?

    init() {}

    /// Synchronous setup helper for previews and tests.
    init(previewGraph: AgentMemoryGraph, mode: AgentGraphViewMode = .globe) {
        self.graph = previewGraph
        self.mode = mode
        self.camera = AgentGraphCamera(mode: mode)
        self.autoRotate = false
        let ids = previewGraph.entities.map(\.id)
        let edges = previewGraph.relationships.map { (source: $0.source, target: $0.target) }
        self.positions = AgentGraphLayout.positions(nodeIDs: ids, edges: edges, mode: mode)
        self.visibility = AgentGraphVisibility(edges: edgeDescriptors(for: previewGraph), selection: nil)
        self.isLaidOut = true
    }

    var edgeDescriptors: [AgentGraphEdgeDescriptor] {
        edgeDescriptors(for: graph)
    }

    private func edgeDescriptors(for graph: AgentMemoryGraph) -> [AgentGraphEdgeDescriptor] {
        graph.relationships.map { AgentGraphEdgeDescriptor(id: $0.id, source: $0.source, target: $0.target) }
    }

    func adopt(_ updated: AgentMemoryGraph) {
        graph = updated
        if let current = selection {
            recomputeSelection(query: current.query, mode: current.mode, animateToMatches: false)
        } else {
            visibility = AgentGraphVisibility(edges: edgeDescriptors, selection: nil)
        }
        if case .entity(let id)? = inspected, !graph.entities.contains(where: { $0.id == id }) {
            inspected = nil
        }
        if case .relationship(let id)? = inspected, !graph.relationships.contains(where: { $0.id == id }) {
            inspected = nil
        }
        scheduleLayout()
    }

    func applyFilter(query: String, mode: AgentGraphSelectionMode? = nil) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            selection = nil
            visibility = AgentGraphVisibility(edges: edgeDescriptors, selection: nil)
            return
        }
        recomputeSelection(query: trimmed, mode: mode ?? selection?.mode ?? .highlight, animateToMatches: true)
    }

    func setSelectionMode(_ mode: AgentGraphSelectionMode) {
        guard let current = selection, current.mode != mode else { return }
        recomputeSelection(query: current.query, mode: mode, animateToMatches: false)
    }

    private func recomputeSelection(query: String, mode: AgentGraphSelectionMode, animateToMatches: Bool) {
        let entityMatches = graph.entities
            .filter { $0.name.localizedCaseInsensitiveContains(query) }
            .map(\.id)
        let matchedSet = Set(entityMatches)
        let relationshipMatches = graph.relationships
            .filter {
                $0.label.localizedCaseInsensitiveContains(query)
                    || (matchedSet.contains($0.source) && matchedSet.contains($0.target))
            }
            .map(\.id)
        let next = AgentGraphSelection(
            mode: mode,
            entityIDs: entityMatches,
            relationshipIDs: relationshipMatches,
            query: query
        )
        let isNew = next.entityIDs != selection?.entityIDs || next.relationshipIDs != selection?.relationshipIDs
        selection = next
        visibility = AgentGraphVisibility(edges: edgeDescriptors, selection: next)
        if case .entity(let id)? = inspected, !visibility.shows(entity: id) { inspected = nil }
        if case .relationship(let id)? = inspected, !visibility.shows(relationship: id) { inspected = nil }
        if animateToMatches && isNew { turnToSelection() }
    }

    private func scheduleLayout() {
        let ids = graph.entities.map(\.id)
        if ids.isEmpty {
            layoutTask?.cancel()
            positions = [:]
            isLaidOut = true
            return
        }
        let edges = graph.relationships.map { (source: $0.source, target: $0.target) }
        let previous = positions
        let targetMode = mode
        layoutTask?.cancel()
        layoutTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                AgentGraphLayout.positions(nodeIDs: ids, edges: edges, mode: targetMode, previous: previous)
            }.value
            guard !Task.isCancelled, let self, self.mode == targetMode else { return }
            self.positions = result
            self.isLaidOut = true
        }
    }

    /// Turns the globe so matched elements rotate to the front.
    private func turnToSelection() {
        guard mode == .globe, let selection else { return }
        let ends = graph.relationships
            .filter { selection.relationshipIDs.contains($0.id) }
            .flatMap { [$0.source, $0.target] }
        let points = (selection.entityIDs + ends).compactMap { positions[$0] }
        guard !points.isEmpty else { return }
        let middle = points.reduce(SIMD3<Double>.zero, +)
        guard simd_length(middle) > 1e-6 else { return }
        animateCamera(to: camera.focused(on: simd_normalize(middle), zoom: camera.zoom, in: .zero))
    }

    // MARK: Camera

    func hit(at point: CGPoint, in size: CGSize) -> AgentGraphElementRef? {
        AgentGraphHitTest.element(
            at: point,
            entityIDs: graph.entities.map(\.id),
            edges: edgeDescriptors,
            positions: positions,
            camera: camera,
            visibility: visibility,
            size: size
        )
    }

    func stopCamera() {
        cameraTask?.cancel()
        cameraTask = nil
    }

    /// Quiet orbit (one full turn every two minutes) using the same camera as hit testing.
    func rotateAutomatically(seconds: Double) {
        guard mode == .globe, isLaidOut, inspected == nil, cameraTask == nil else { return }
        let yaw = simd_quatd(angle: seconds * .pi / 60, axis: SIMD3(0, 1, 0))
        camera.rotation = simd_normalize(yaw * camera.rotation)
    }

    /// Smoothly eases the camera to `target`; a new gesture or focus cancels it.
    func animateCamera(to target: AgentGraphCamera, duration: Double = 0.42) {
        cameraTask?.cancel()
        let start = camera
        cameraTask = Task { [weak self] in
            let frames = max(Int(duration * 60), 1)
            for frame in 1...frames {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, let self else { return }
                let t = Double(frame) / Double(frames)
                self.camera = start.interpolated(to: target, t: t * t * (3 - 2 * t))
            }
            self?.cameraTask = nil
        }
    }

    func focus(on element: AgentGraphElementRef, anchor: CGSize = .zero, in size: CGSize, reduceMotion: Bool = false) {
        guard let position = AgentGraphHitTest.position(of: element, edges: edgeDescriptors, positions: positions) else { return }
        let zoom: Double
        switch element {
        case .entity: zoom = max(camera.zoom, 2.0)
        case .relationship: zoom = max(camera.zoom, 1.5)
        }
        let target = camera.focused(on: position, zoom: zoom, anchor: anchor, in: size)
        if reduceMotion {
            stopCamera()
            camera = target
        } else {
            animateCamera(to: target)
        }
    }

    func screenPoint(of element: AgentGraphElementRef, in size: CGSize) -> CGPoint? {
        guard let position = AgentGraphHitTest.position(of: element, edges: edgeDescriptors, positions: positions) else { return nil }
        return camera.project(position, in: size).point
    }

    func resetCamera() {
        animateCamera(to: AgentGraphCamera(mode: mode))
    }

    // MARK: Lookups

    func entity(_ id: UUID) -> AgentMemoryGraph.Entity? {
        graph.entities.first { $0.id == id }
    }

    func relationship(_ id: UUID) -> AgentMemoryGraph.Relationship? {
        graph.relationships.first { $0.id == id }
    }
}
