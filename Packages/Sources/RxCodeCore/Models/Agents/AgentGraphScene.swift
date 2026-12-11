import CoreGraphics
import Foundation
import simd

/// How an agent memory graph is laid out and navigated.
public enum AgentGraphViewMode: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    /// Entities arranged around an invisible 3D sphere that can be spun.
    case globe
    /// Entities on a force-directed 2D plane that can be panned.
    case plane

    public var id: String { rawValue }
}

/// How an active search/filter selection affects unmatched graph elements.
public enum AgentGraphSelectionMode: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    /// Dim unmatched entities and relationships.
    case highlight
    /// Hide unmatched entities and relationships, keeping endpoints of matched relationships.
    case isolate

    public var id: String { rawValue }
}

/// Active filter selection over entities and relationships in the graph.
public struct AgentGraphSelection: Sendable, Hashable {
    public var mode: AgentGraphSelectionMode
    public var entityIDs: [UUID]
    public var relationshipIDs: [UUID]
    public var query: String

    public init(
        mode: AgentGraphSelectionMode = .highlight,
        entityIDs: [UUID],
        relationshipIDs: [UUID],
        query: String
    ) {
        self.mode = mode
        self.entityIDs = entityIDs
        self.relationshipIDs = relationshipIDs
        self.query = query
    }
}

/// Lightweight directed edge descriptor for layout, visibility, and hit-testing.
public struct AgentGraphEdgeDescriptor: Sendable, Hashable {
    public let id: UUID
    public let source: UUID
    public let target: UUID

    public init(id: UUID, source: UUID, target: UUID) {
        self.id = id
        self.source = source
        self.target = target
    }
}

/// Node positions: unit vectors on the sphere for `.globe`, or on a density-scaled plane with z = 0 for `.plane`.
/// Deterministic so a graph opens with the same arrangement; `previous` keeps existing entities nearby after edits.
public enum AgentGraphLayout {
    public static func positions(
        nodeIDs: [UUID],
        edges: [(source: UUID, target: UUID)],
        mode: AgentGraphViewMode,
        previous: [UUID: SIMD3<Double>] = [:]
    ) -> [UUID: SIMD3<Double>] {
        let count = nodeIDs.count
        guard count > 0 else { return [:] }
        if count == 1 {
            return [nodeIDs[0]: previous[nodeIDs[0]] ?? (mode == .globe ? SIMD3(0, 0, 1) : .zero)]
        }
        // Nothing new to place: editing a label doesn't reshuffle existing nodes.
        if nodeIDs.allSatisfy({ previous[$0] != nil }) {
            return Dictionary(uniqueKeysWithValues: nodeIDs.map { ($0, previous[$0]!) })
        }
        var index: [UUID: Int] = [:]
        index.reserveCapacity(count)
        for (position, id) in nodeIDs.enumerated() { index[id] = position }
        let links = edges.compactMap { edge -> (Int, Int)? in
            guard let a = index[edge.source], let b = index[edge.target], a != b else { return nil }
            return (a, b)
        }
        let order = connectedOrder(count: count, links: links)
        var points = [SIMD3<Double>](repeating: .zero, count: count)
        for (rank, node) in order.enumerated() {
            points[node] = previous[nodeIDs[node]] ?? seed(rank: rank, count: count, mode: mode)
        }
        let budget = iterations(count: count, isRefinement: nodeIDs.contains { previous[$0] != nil })
        switch mode {
        case .globe: relaxOnSphere(&points, links: links, iterations: budget)
        case .plane: relaxOnPlane(&points, links: links, iterations: budget)
        }
        var result: [UUID: SIMD3<Double>] = [:]
        result.reserveCapacity(count)
        for (position, id) in nodeIDs.enumerated() { result[id] = points[position] }
        return result
    }

    private static func iterations(count: Int, isRefinement: Bool) -> Int {
        let affordable = 30_000_000 / max(count * count, 1)
        return min(isRefinement ? 40 : 160, max(isRefinement ? 8 : 20, affordable))
    }

    /// Breadth-first by component so connected entities start adjacent to one another.
    private static func connectedOrder(count: Int, links: [(Int, Int)]) -> [Int] {
        var neighbours = [[Int]](repeating: [], count: count)
        for (a, b) in links {
            neighbours[a].append(b)
            neighbours[b].append(a)
        }
        var seen = [Bool](repeating: false, count: count)
        var order: [Int] = []
        order.reserveCapacity(count)
        let byDegree = (0..<count).sorted { left, right in
            let leftDegree = neighbours[left].count
            let rightDegree = neighbours[right].count
            return leftDegree == rightDegree ? left < right : leftDegree > rightDegree
        }
        for start in byDegree where !seen[start] {
            seen[start] = true
            var head = order.count
            order.append(start)
            while head < order.count {
                for next in neighbours[order[head]] where !seen[next] {
                    seen[next] = true
                    order.append(next)
                }
                head += 1
            }
        }
        return order
    }

    private static func seed(rank: Int, count: Int, mode: AgentGraphViewMode) -> SIMD3<Double> {
        let golden = Double.pi * (3 - 5.0.squareRoot())
        let angle = golden * Double(rank)
        switch mode {
        case .globe:
            let y = 1 - 2 * (Double(rank) + 0.5) / Double(count)
            let radius = (1 - y * y).squareRoot()
            return SIMD3(radius * cos(angle), y, radius * sin(angle))
        case .plane:
            let radius = ((Double(rank) + 0.5) / Double(count)).squareRoot()
            return SIMD3(radius * cos(angle), radius * sin(angle), 0)
        }
    }

    private static func relaxOnSphere(_ points: inout [SIMD3<Double>], links: [(Int, Int)], iterations: Int) {
        let count = points.count
        var forces = [SIMD3<Double>](repeating: .zero, count: count)
        let spacing = (4 * Double.pi / Double(count)).squareRoot()
        for iteration in 0..<iterations {
            let heat = 0.12 * (1 - Double(iteration) / Double(max(iterations, 1))) + 0.004
            for i in 0..<count { forces[i] = .zero }
            for i in 0..<count {
                for j in (i + 1)..<max(count, i + 1) {
                    let delta = points[i] - points[j]
                    let distanceSquared = max(simd_length_squared(delta), 1e-6)
                    let push = delta * (spacing * spacing / distanceSquared)
                    forces[i] += push
                    forces[j] -= push
                }
            }
            for (a, b) in links {
                let delta = points[b] - points[a]
                let pull = delta * (max(0, simd_length(delta) - spacing) / spacing) * 0.35
                forces[a] += pull
                forces[b] -= pull
            }
            for i in 0..<count {
                // Only move along the tangent plane of the sphere surface.
                let tangent = forces[i] - points[i] * simd_dot(forces[i], points[i])
                let length = simd_length(tangent)
                if length > 1e-9 { points[i] += tangent / length * min(length * 0.02, heat) }
                points[i] = simd_normalize(points[i])
            }
        }
    }

    private static func relaxOnPlane(_ points: inout [SIMD3<Double>], links: [(Int, Int)], iterations: Int) {
        let count = points.count
        var forces = [SIMD3<Double>](repeating: .zero, count: count)
        let spacing = (4 / Double(count)).squareRoot()
        for iteration in 0..<iterations {
            let heat = 0.14 * (1 - Double(iteration) / Double(max(iterations, 1))) + 0.003
            for i in 0..<count { forces[i] = .zero }
            for i in 0..<count {
                for j in (i + 1)..<max(count, i + 1) {
                    let delta = points[i] - points[j]
                    let distanceSquared = max(simd_length_squared(delta), 1e-6)
                    let push = delta * (spacing * spacing / distanceSquared)
                    forces[i] += push
                    forces[j] -= push
                }
            }
            for (a, b) in links {
                let delta = points[b] - points[a]
                let pull = delta * (max(0, simd_length(delta) - spacing) / spacing) * 0.35
                forces[a] += pull
                forces[b] -= pull
            }
            for i in 0..<count {
                // Weak pull to origin keeps disconnected components in view.
                forces[i] -= points[i] * 0.4
                let length = simd_length(forces[i])
                if length > 1e-9 { points[i] += forces[i] / length * min(length * 0.02, heat) }
            }
        }
        let extent = points.reduce(1e-6) { max($0, max(abs($1.x), abs($1.y))) }
        let spread = max(1, sqrt(Double(count) / 18))
        points = points.map { SIMD3($0.x / extent * spread, $0.y / extent * spread, 0) }
    }
}

/// Screen projection of a 3D graph coordinate.
public struct AgentGraphProjection: Sendable, Hashable {
    public var point: CGPoint
    /// 1 faces the viewer, -1 is the far side of the globe; always 1 on the plane.
    public var depth: Double
    /// Perspective scale factor.
    public var scale: Double

    public init(point: CGPoint, depth: Double, scale: Double) {
        self.point = point
        self.depth = depth
        self.scale = scale
    }
}

/// Camera state for either globe rotation or plane panning, plus zoom.
public struct AgentGraphCamera: Sendable, Hashable {
    public var mode: AgentGraphViewMode
    public var rotation: simd_quatd
    public var zoom: Double
    public var pan: SIMD2<Double>

    public static let minZoom = 0.5
    public static let maxZoom = 6.0
    private static let viewerDistance = 3.2

    public init(
        mode: AgentGraphViewMode,
        rotation: simd_quatd = simd_quatd(angle: 0, axis: SIMD3(0, 1, 0)),
        zoom: Double = 1,
        pan: SIMD2<Double> = .zero
    ) {
        self.mode = mode
        self.rotation = rotation
        self.zoom = zoom
        self.pan = pan
    }

    private func radius(in size: CGSize) -> Double {
        min(size.width, size.height) * 0.42 * zoom
    }

    public func project(_ position: SIMD3<Double>, in size: CGSize) -> AgentGraphProjection {
        let centre = SIMD2(size.width / 2 + pan.x, size.height / 2 + pan.y)
        let radius = radius(in: size)
        switch mode {
        case .plane:
            return AgentGraphProjection(
                point: CGPoint(x: centre.x + position.x * radius, y: centre.y - position.y * radius),
                depth: 1,
                scale: 1
            )
        case .globe:
            let turned = rotation.act(position)
            let perspective = Self.viewerDistance / (Self.viewerDistance - turned.z)
            return AgentGraphProjection(
                point: CGPoint(x: centre.x + turned.x * radius * perspective, y: centre.y - turned.y * radius * perspective),
                depth: turned.z,
                scale: perspective
            )
        }
    }

    /// Spins the globe by a drag regardless of zoom; pans the plane.
    public func dragged(by translation: CGSize, in size: CGSize) -> AgentGraphCamera {
        var next = self
        switch mode {
        case .plane:
            next.pan += SIMD2(translation.width, translation.height)
        case .globe:
            let radius = max(radius(in: size), 1)
            let yaw = simd_quatd(angle: translation.width / radius, axis: SIMD3(0, 1, 0))
            let pitch = simd_quatd(angle: translation.height / radius, axis: SIMD3(1, 0, 0))
            next.rotation = simd_normalize(yaw * pitch * rotation)
        }
        return next
    }

    public func zoomed(by factor: Double) -> AgentGraphCamera {
        var next = self
        next.zoom = min(Self.maxZoom, max(Self.minZoom, zoom * factor))
        return next
    }

    /// Brings `position` to `anchor` (screen offset from the view's centre), at `zoom`.
    public func focused(
        on position: SIMD3<Double>,
        zoom target: Double,
        anchor: CGSize = .zero,
        in size: CGSize
    ) -> AgentGraphCamera {
        var next = self
        next.zoom = min(Self.maxZoom, max(Self.minZoom, target))
        switch mode {
        case .plane:
            let radius = min(size.width, size.height) * 0.42 * next.zoom
            next.pan = SIMD2(anchor.width - position.x * radius, anchor.height + position.y * radius)
        case .globe:
            let turned = rotation.act(position)
            let length = simd_length(turned)
            if length > 1e-9 {
                next.rotation = simd_normalize(simd_quatd(from: turned / length, to: SIMD3(0, 0, 1)) * rotation)
            }
            next.pan = SIMD2(anchor.width, anchor.height)
        }
        return next
    }

    /// Frames a group of positions with padding around the viewport centre.
    public func centered(on points: [SIMD3<Double>], in size: CGSize) -> AgentGraphCamera {
        guard !points.isEmpty, size.width > 0, size.height > 0 else { return self }
        let middle = points.reduce(.zero, +) / Double(points.count)
        var next = focused(on: middle, zoom: 1, in: size)
        let projected = points.map { next.project($0, in: size).point }
        let minX = projected.map(\.x).min()!, maxX = projected.map(\.x).max()!
        let minY = projected.map(\.y).min()!, maxY = projected.map(\.y).max()!
        let fit = min(size.width * 0.75 / max(maxX - minX, 1), size.height * 0.75 / max(maxY - minY, 1))
        next.zoom = min(2.2, max(Self.minZoom, fit))
        let boundsCentre = SIMD2((minX + maxX) / 2 - size.width / 2, (minY + maxY) / 2 - size.height / 2)
        next.pan = (next.pan - boundsCentre) * next.zoom
        return next
    }

    /// Smooth camera interpolation from `self` to `other` at `t` in 0...1.
    public func interpolated(to other: AgentGraphCamera, t: Double) -> AgentGraphCamera {
        var next = other
        next.rotation = simd_slerp(rotation, other.rotation, t)
        next.zoom = exp(log(zoom) + (log(other.zoom) - log(zoom)) * t)
        next.pan = pan + (other.pan - pan) * t
        return next
    }
}

/// Determines which graph elements are shown, emphasized, or dimmed under a filter selection.
public struct AgentGraphVisibility: Sendable {
    public let selection: AgentGraphSelection?
    public let selectedEntities: Set<UUID>
    public let selectedRelationships: Set<UUID>
    private let endpointEntities: Set<UUID>

    public init(edges: [AgentGraphEdgeDescriptor] = [], selection: AgentGraphSelection? = nil) {
        self.selection = selection
        selectedEntities = Set(selection?.entityIDs ?? [])
        selectedRelationships = Set(selection?.relationshipIDs ?? [])
        var ends = Set<UUID>()
        if !selectedRelationships.isEmpty {
            for edge in edges where selectedRelationships.contains(edge.id) {
                ends.insert(edge.source)
                ends.insert(edge.target)
            }
        }
        endpointEntities = ends
    }

    public func shows(entity id: UUID) -> Bool {
        selection?.mode != .isolate || selectedEntities.contains(id) || endpointEntities.contains(id)
    }

    public func shows(relationship id: UUID) -> Bool {
        selection?.mode != .isolate || selectedRelationships.contains(id)
    }

    public func stands(entity id: UUID) -> Bool { selectedEntities.contains(id) }
    public func stands(relationship id: UUID) -> Bool { selectedRelationships.contains(id) }
    public func dims(entity id: UUID) -> Bool { selection != nil && !selectedEntities.contains(id) && !endpointEntities.contains(id) }
    public func dims(relationship id: UUID) -> Bool { selection != nil && !selectedRelationships.contains(id) }
}

/// An entity or relationship picked on the canvas.
public enum AgentGraphElementRef: Sendable, Hashable, Identifiable {
    case entity(UUID)
    case relationship(UUID)

    public var id: String {
        switch self {
        case .entity(let id): "entity:\(id.uuidString)"
        case .relationship(let id): "relationship:\(id.uuidString)"
        }
    }
}

/// Hit-tests projected graph elements: entities win over relationships, and nearer entities win over farther ones.
public enum AgentGraphHitTest {
    public static let nodeRadius = 24.0
    public static let edgeTolerance = 12.0

    public static func element(
        at point: CGPoint,
        entityIDs: [UUID],
        edges: [AgentGraphEdgeDescriptor],
        positions: [UUID: SIMD3<Double>],
        camera: AgentGraphCamera,
        visibility: AgentGraphVisibility,
        size: CGSize
    ) -> AgentGraphElementRef? {
        var best: (id: UUID, score: Double)?
        for id in entityIDs where visibility.shows(entity: id) {
            guard let position = positions[id] else { continue }
            let projection = camera.project(position, in: size)
            let distance = Double(hypot(projection.point.x - point.x, projection.point.y - point.y))
            guard distance <= nodeRadius else { continue }
            let score = distance - projection.depth * 12
            if best == nil || score < best!.score { best = (id, score) }
        }
        if let best { return .entity(best.id) }
        var nearest: (id: UUID, distance: Double)?
        for edge in edges where visibility.shows(relationship: edge.id) {
            guard let a = positions[edge.source], let b = positions[edge.target] else { continue }
            let distance = segmentDistance(point, camera.project(a, in: size).point, camera.project(b, in: size).point)
            if distance <= edgeTolerance, nearest == nil || distance < nearest!.distance {
                nearest = (edge.id, distance)
            }
        }
        return nearest.map { .relationship($0.id) }
    }

    /// Position used to focus the camera and anchor popovers for an entity or relationship.
    public static func position(
        of element: AgentGraphElementRef,
        edges: [AgentGraphEdgeDescriptor],
        positions: [UUID: SIMD3<Double>]
    ) -> SIMD3<Double>? {
        switch element {
        case .entity(let id):
            return positions[id]
        case .relationship(let id):
            guard let edge = edges.first(where: { $0.id == id }),
                  let a = positions[edge.source],
                  let b = positions[edge.target] else { return nil }
            return (a + b) / 2
        }
    }

    public static func segmentDistance(_ point: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(point.x - a.x, point.y - a.y) }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        return hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy))
    }
}
