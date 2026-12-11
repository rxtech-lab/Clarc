import AppKit
import RxCodeCore
import simd
import SwiftUI

/// Actions offered from a right-click context menu on a graph element.
struct AgentGraphContextActions {
    let inspect: (AgentGraphElementRef, CGSize) -> Void
    let edit: (AgentGraphElementRef) -> Void
    let addRelationshipFrom: (UUID) -> Void
    let delete: (AgentGraphElementRef) -> Void
}

/// Draws the graph on a SwiftUI `Canvas` over a 3D starfield sky: drag spins the globe or pans the plane,
/// pinch zooms, tap focuses and inspects an entity or relationship, right-click opens actions.
struct AgentGraphCanvasView: View {
    @Bindable var model: AgentGraphSceneModel
    let onTap: (AgentGraphElementRef?, CGSize) -> Void
    let contextActions: AgentGraphContextActions

    @GestureState private var isTouching = false
    @State private var rotationResumeTime = ContinuousClock.now
    @State private var dragStart: AgentGraphCamera?
    @State private var pinchStart: AgentGraphCamera?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var rotatesAutomatically: Bool {
        model.autoRotate && !reduceMotion && scenePhase == .active && model.mode == .globe
            && model.inspected == nil && !isTouching && dragStart == nil && pinchStart == nil
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            Canvas(rendersAsynchronously: false) { context, canvasSize in
                AgentGraphRenderer(
                    graph: model.graph,
                    positions: model.positions,
                    camera: model.camera,
                    visibility: model.visibility,
                    inspected: model.inspected
                ).draw(in: &context, size: canvasSize)
            }
            .background {
                AgentGraphBackdrop(camera: model.camera)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .background {
                AgentGraphContextMenuSurface { point in
                    pauseAutomaticRotation()
                    guard let element = model.hit(at: point, in: size) else { return nil }
                    return contextMenuDescriptor(for: element, size: size)
                }
                .accessibilityHidden(true)
            }
            .simultaneousGesture(tap(size: size))
            .gesture(drag(size: size))
            .simultaneousGesture(pinch)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .updating($isTouching) { _, touching, _ in touching = true }
            )
            .onChange(of: model.autoRotate) { _, enabled in
                if enabled { rotationResumeTime = .now }
            }
            .onChange(of: isTouching) { _, _ in pauseAutomaticRotation() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Graph Memory"))
            .accessibilityIdentifier("agent-graph-canvas")
            .accessibilityChildren { accessibleElements(size: size) }
            .task(id: rotatesAutomatically) {
                guard rotatesAutomatically else { return }
                let clock = ContinuousClock()
                var previous = clock.now
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(33)) }
                    catch { return }
                    let now = clock.now
                    let elapsed = previous.duration(to: now).components
                    previous = now
                    let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                    guard rotatesAutomatically, now >= rotationResumeTime else { continue }
                    model.rotateAutomatically(seconds: min(seconds, 0.1))
                }
            }
        }
    }

    private func pauseAutomaticRotation() {
        rotationResumeTime = ContinuousClock.now.advanced(by: .seconds(30))
    }

    private func tap(size: CGSize) -> some Gesture {
        SpatialTapGesture(count: 1, coordinateSpace: .local)
            .onEnded { tap in
                pauseAutomaticRotation()
                let element = model.hit(at: tap.location, in: size)
                onTap(element, size)
            }
    }

    private func drag(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                pauseAutomaticRotation()
                if dragStart == nil {
                    model.stopCamera()
                    dragStart = model.camera
                }
                if let dragStart {
                    model.camera = dragStart.dragged(by: value.translation, in: size)
                }
            }
            .onEnded { _ in
                dragStart = nil
                pauseAutomaticRotation()
            }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                pauseAutomaticRotation()
                if pinchStart == nil {
                    model.stopCamera()
                    pinchStart = model.camera
                }
                if let pinchStart {
                    model.camera.zoom = pinchStart.zoomed(by: value.magnification).zoom
                }
            }
            .onEnded { _ in
                pinchStart = nil
                pauseAutomaticRotation()
            }
    }

    private func contextMenuDescriptor(for element: AgentGraphElementRef, size: CGSize) -> AgentGraphContextMenuDescriptor {
        switch element {
        case .entity(let id):
            return AgentGraphContextMenuDescriptor(
                showDetails: { contextActions.inspect(element, size) },
                addRelationship: { contextActions.addRelationshipFrom(id) },
                editTitle: String(localized: "Rename Entity…"),
                edit: { contextActions.edit(element) },
                deleteTitle: String(localized: "Delete Entity…"),
                delete: { contextActions.delete(element) }
            )
        case .relationship:
            return AgentGraphContextMenuDescriptor(
                showDetails: { contextActions.inspect(element, size) },
                addRelationship: nil,
                editTitle: String(localized: "Edit Relationship…"),
                edit: { contextActions.edit(element) },
                deleteTitle: String(localized: "Delete Relationship…"),
                delete: { contextActions.delete(element) }
            )
        }
    }

    @ViewBuilder
    private func accessibleElements(size: CGSize) -> some View {
        if model.graph.entities.count <= 100 {
            ForEach(model.graph.entities.filter { model.visibility.shows(entity: $0.id) }) { entity in
                if let position = model.positions[entity.id] {
                    let projection = model.camera.project(position, in: size)
                    if projection.depth >= -0.1 {
                        Button(entity.name) {
                            pauseAutomaticRotation()
                            onTap(.entity(entity.id), size)
                        }
                        .frame(width: 32, height: 32)
                        .position(projection.point)
                        .accessibilityIdentifier("agent-graph-entity-\(entity.id.uuidString)")
                    }
                }
            }
        }
    }
}

/// Deterministic 3D sky: stars and nebulae rotate with the globe camera.
private struct AgentGraphBackdrop: View {
    let camera: AgentGraphCamera
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private struct Star {
        let position: SIMD3<Double>
        let brightness: Double
        let radius: Double
    }

    private static let stars: [Star] = {
        var seed: UInt64 = 0xC05505
        func random() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(UInt64.max >> 11)
        }
        return (0..<700).map { index in
            let longitude = random() * 2 * .pi
            // Most stars form a tilted Milky Way band, with a scattered outer field.
            let latitude = index < 430 ? (random() + random() - 1) * 0.22 : asin(random() * 2 - 1)
            let direction = SIMD3(cos(latitude) * cos(longitude), sin(latitude), cos(latitude) * sin(longitude))
            let tilt = simd_quatd(angle: 0.55, axis: SIMD3(0, 0, 1))
            return Star(
                position: tilt.act(direction),
                brightness: 0.25 + random() * 0.65,
                radius: 0.5 + pow(random(), 4) * 0.65
            )
        }
    }()

    var body: some View {
        let dark = colorScheme == .dark
        Canvas { context, size in
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(
                    dark
                        ? Color(red: 0.015, green: 0.02, blue: 0.055)
                        : Color(red: 0.94, green: 0.955, blue: 0.985)
                )
            )
            guard contrast != .increased else { return }
            let focal = max(size.width, size.height) * 0.65 * pow(camera.zoom, 0.25)
            let rotation = camera.mode == .globe ? camera.rotation : simd_quatd(angle: 0, axis: SIMD3(0, 1, 0))
            func project(_ position: SIMD3<Double>) -> (CGPoint, Double)? {
                let turned = rotation.act(position)
                guard turned.z > 0.12 else { return nil }
                return (
                    CGPoint(
                        x: size.width / 2 + turned.x / turned.z * focal,
                        y: size.height / 2 - turned.y / turned.z * focal
                    ),
                    turned.z
                )
            }
            for index in 0..<24 {
                let angle = Double(index) / 24 * 2 * .pi
                let direction = simd_quatd(angle: 0.55, axis: SIMD3(0, 0, 1))
                    .act(SIMD3(cos(angle), 0, sin(angle)))
                guard let (point, depth) = project(direction) else { continue }
                let radius = focal * 0.24 / depth
                let color: Color = index.isMultiple(of: 3) ? .purple : .cyan
                context.fill(
                    Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
                    with: .radialGradient(
                        Gradient(colors: [color.opacity(dark ? 0.065 : 0.035), .clear]),
                        center: point,
                        startRadius: 0,
                        endRadius: radius
                    )
                )
            }
            for star in Self.stars {
                guard let (point, depth) = project(star.position),
                      CGRect(origin: .zero, size: size).insetBy(dx: -4, dy: -4).contains(point) else { continue }
                let radius = star.radius / sqrt(depth)
                // Keep the central area quiet so the galaxy reads gently at the periphery.
                let distance = hypot(
                    (point.x - size.width / 2) / max(size.width / 2, 1),
                    (point.y - size.height / 2) / max(size.height / 2, 1)
                )
                let peripheral = 0.35 + 0.65 * min(distance * distance, 1)
                let opacity = star.brightness * (dark ? 0.6 : 0.4) * peripheral
                let color: Color = dark ? .white : .indigo
                context.fill(
                    Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
                    with: .color(color.opacity(opacity))
                )
            }
        }
        .clipped()
    }
}

/// Renders one frame of the agent memory graph onto a SwiftUI `GraphicsContext`.
private struct AgentGraphRenderer {
    let graph: AgentMemoryGraph
    let positions: [UUID: SIMD3<Double>]
    let camera: AgentGraphCamera
    let visibility: AgentGraphVisibility
    let inspected: AgentGraphElementRef?

    private static let maxLabels = 80
    private static let detailedEdgeLimit = 800

    func draw(in context: inout GraphicsContext, size: CGSize) {
        var degrees: [UUID: Int] = [:]
        for link in graph.relationships {
            degrees[link.source, default: 0] += 1
            degrees[link.target, default: 0] += 1
        }
        drawEdges(in: &context, size: size, degrees: degrees)
        drawEdgeLabels(in: &context, size: size)
        drawNodes(in: &context, size: size, degrees: degrees)
    }

    private func drawEdges(in context: inout GraphicsContext, size: CGSize, degrees: [UUID: Int]) {
        var front = Path()
        var back = Path()
        var dim = Path()
        var standing = Path()
        var inspectedPath = Path()
        var arrowsFront = Path()
        var arrowsStanding = Path()
        let detailed = graph.relationships.count <= Self.detailedEdgeLimit

        for link in graph.relationships where visibility.shows(relationship: link.id) {
            guard let a = positions[link.source], let b = positions[link.target] else { continue }
            let start = camera.project(a, in: size)
            let end = camera.project(b, in: size)
            let isInspected = inspected == .relationship(link.id)
            let touchesInspectedNode: Bool = {
                if case .entity(let id)? = inspected { return link.source == id || link.target == id }
                return false
            }()
            let stands = visibility.stands(relationship: link.id) || touchesInspectedNode
            let dims = visibility.dims(relationship: link.id) && !touchesInspectedNode

            var line = Path()
            line.move(to: start.point)
            line.addLine(to: end.point)
            if isInspected { inspectedPath.addPath(line) }
            else if stands { standing.addPath(line) }
            else if dims { dim.addPath(line) }
            else if start.depth + end.depth < 0 { back.addPath(line) }
            else { front.addPath(line) }

            if detailed, end.depth >= 0 {
                let arrow = arrowhead(
                    from: start.point,
                    to: end.point,
                    inset: radius(degree: degrees[link.target] ?? 0, projection: end)
                )
                if stands || isInspected { arrowsStanding.addPath(arrow) }
                else if !dims { arrowsFront.addPath(arrow) }
            }
        }

        context.stroke(dim, with: .color(.primary.opacity(0.05)), lineWidth: 0.7)
        context.stroke(back, with: .color(.primary.opacity(0.18)), lineWidth: 0.9)
        context.stroke(
            front,
            with: .color(.primary.opacity(graph.relationships.count > 100 ? 0.16 : 0.30)),
            lineWidth: 1.2
        )
        context.fill(arrowsFront, with: .color(.primary.opacity(0.40)))
        context.stroke(standing, with: .color(.accentColor), lineWidth: 2.2)
        context.fill(arrowsStanding, with: .color(.accentColor))
        context.stroke(inspectedPath, with: .color(.accentColor), lineWidth: 3.2)
    }

    private func drawEdgeLabels(in context: inout GraphicsContext, size: CGSize) {
        let labelsAllowed = graph.relationships.count <= 30 || camera.zoom >= 2
        func priority(_ link: AgentMemoryGraph.Relationship) -> Int {
            if inspected == .relationship(link.id) { return 2 }
            if case .entity(let id)? = inspected, link.source == id || link.target == id { return 1 }
            return visibility.stands(relationship: link.id) ? 1 : 0
        }
        let candidates = graph.relationships.filter { link in
            visibility.shows(relationship: link.id)
                && (priority(link) > 0 || (labelsAllowed && !visibility.dims(relationship: link.id)))
        }.sorted { lhs, rhs in
            let left = priority(lhs), right = priority(rhs)
            return left == right ? lhs.id.uuidString < rhs.id.uuidString : left > right
        }

        let viewport = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 4)
        var occupied: [CGRect] = []
        for link in candidates {
            guard occupied.count < Self.maxLabels else { break }
            guard !link.label.isEmpty,
                  let a = positions[link.source], let b = positions[link.target] else { continue }
            let start = camera.project(a, in: size)
            let end = camera.project(b, in: size)
            guard start.depth + end.depth >= 0 else { continue }
            let emphasized = priority(link) > 0
            let text = context.resolve(
                Text(link.label)
                    .font(.caption.weight(emphasized ? .semibold : .regular))
                    .foregroundStyle(Color.primary)
            )
            let measured = text.measure(in: CGSize(width: min(240, max(1, size.width - 24)), height: 48))
            let middle = CGPoint(x: (start.point.x + end.point.x) / 2, y: (start.point.y + end.point.y) / 2)
            let bounds = CGRect(
                x: middle.x - measured.width / 2 - 6,
                y: middle.y - measured.height / 2 - 4,
                width: measured.width + 12,
                height: measured.height + 8
            )
            guard viewport.contains(bounds), !occupied.contains(where: { $0.intersects(bounds) }) else { continue }
            occupied.append(bounds.insetBy(dx: -4, dy: -3))
            let panel = Path(roundedRect: bounds, cornerRadius: 5)
            context.fill(panel, with: .color(.agentGraphLabelBackground))
            if emphasized { context.stroke(panel, with: .color(.accentColor), lineWidth: 1) }
            context.draw(text, in: bounds.insetBy(dx: 6, dy: 4))
        }
    }

    private func arrowhead(from: CGPoint, to: CGPoint, inset: Double) -> Path {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let length = hypot(dx, dy)
        var path = Path()
        guard length > 1 else { return path }
        let ux = dx / length
        let uy = dy / length
        let tip = CGPoint(x: to.x - ux * inset, y: to.y - uy * inset)
        let base = CGPoint(x: tip.x - ux * 7, y: tip.y - uy * 7)
        path.move(to: tip)
        path.addLine(to: CGPoint(x: base.x - uy * 3.5, y: base.y + ux * 3.5))
        path.addLine(to: CGPoint(x: base.x + uy * 3.5, y: base.y - ux * 3.5))
        path.closeSubpath()
        return path
    }

    private func radius(degree: Int, projection: AgentGraphProjection) -> Double {
        (6.5 + min(Double(degree), 10) * 0.55) * projection.scale * min(camera.zoom.squareRoot(), 2.4)
    }

    private func drawNodes(in context: inout GraphicsContext, size: CGSize, degrees: [UUID: Int]) {
        var items: [(entity: AgentMemoryGraph.Entity, projection: AgentGraphProjection)] = []
        items.reserveCapacity(graph.entities.count)
        for entity in graph.entities where visibility.shows(entity: entity.id) {
            guard let position = positions[entity.id] else { continue }
            items.append((entity, camera.project(position, in: size)))
        }
        // Far side first so nearer entities paint over farther ones.
        items.sort { $0.projection.depth < $1.projection.depth }

        var labels = 0
        var occupiedLabels: [CGRect] = []

        for (entity, projection) in items {
            let r = radius(degree: degrees[entity.id] ?? 0, projection: projection)
            let bounds = CGRect(x: projection.point.x - r, y: projection.point.y - r, width: r * 2, height: r * 2)
            guard bounds.insetBy(dx: -80, dy: -40).intersects(CGRect(origin: .zero, size: size)) else { continue }

            let stands = visibility.stands(entity: entity.id)
            let dims = visibility.dims(entity: entity.id)
            let isInspected = inspected == .entity(entity.id)
            let isBack = projection.depth < 0
            let opacity = stands || isInspected ? 1 : dims ? 0.14 : isBack ? 0.28 + 0.4 * (1 + projection.depth) : 1
            let circle = Path(ellipseIn: bounds)
            var layer = context
            layer.opacity = opacity

            if stands || isInspected {
                let halo = Path(ellipseIn: bounds.insetBy(dx: -5, dy: -5))
                layer.fill(halo, with: .color(Color.accentColor.opacity(0.28)))
                layer.stroke(halo, with: .color(.accentColor), lineWidth: 2)
            }

            let tint = AgentGraphPalette.color(for: entity)
            layer.fill(Path(ellipseIn: bounds.insetBy(dx: -3, dy: -3)), with: .color(tint.opacity(0.10)))
            layer.fill(
                circle,
                with: .linearGradient(
                    Gradient(colors: [tint.mix(with: .white, by: 0.3), tint, tint.mix(with: .black, by: 0.22)]),
                    startPoint: CGPoint(x: bounds.minX, y: bounds.minY),
                    endPoint: CGPoint(x: bounds.maxX, y: bounds.maxY)
                )
            )
            layer.stroke(
                circle,
                with: .color(isInspected || stands ? .accentColor : .white.opacity(0.7)),
                lineWidth: isInspected ? 2.5 : stands ? 2 : 0.8
            )

            if !dims, isInspected || stands || (!isBack && labels < Self.maxLabels) {
                let text = Text(entity.name)
                    .font(.caption2.weight(stands || isInspected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                let resolved = layer.resolve(text)
                let measured = resolved.measure(in: CGSize(width: 180, height: 36))
                let labelBounds = CGRect(
                    x: projection.point.x - measured.width / 2 - 5,
                    y: projection.point.y + r + 4,
                    width: measured.width + 10,
                    height: measured.height + 6
                )
                guard isInspected || stands || !occupiedLabels.contains(where: { $0.intersects(labelBounds) }) else { continue }
                labels += 1
                occupiedLabels.append(labelBounds.insetBy(dx: -3, dy: -2))
                layer.fill(
                    Path(roundedRect: labelBounds, cornerRadius: 5),
                    with: .color(Color.agentGraphLabelBackground.opacity(0.85))
                )
                layer.draw(resolved, in: labelBounds.insetBy(dx: 5, dy: 3))
            }
        }
    }
}

private extension Color {
    static var agentGraphLabelBackground: Color {
        Color(nsColor: .windowBackgroundColor)
    }
}

// MARK: - macOS Context Menu Surface

private struct AgentGraphContextMenuDescriptor {
    let showDetails: () -> Void
    let addRelationship: (() -> Void)?
    let editTitle: String
    let edit: () -> Void
    let deleteTitle: String
    let delete: () -> Void
}

/// Observes secondary clicks without intercepting SwiftUI primary gestures on the canvas.
private struct AgentGraphContextMenuSurface: NSViewRepresentable {
    var descriptorAt: (CGPoint) -> AgentGraphContextMenuDescriptor?

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.descriptorAt = descriptorAt
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.stopMonitoring()
    }

    final class Surface: NSView {
        var descriptorAt: ((CGPoint) -> AgentGraphContextMenuDescriptor?)?
        private var pendingDescriptor: AgentGraphContextMenuDescriptor?
        override var isFlipped: Bool { true }

        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, event.window === window,
                          !self.isHiddenOrHasHiddenAncestor,
                          event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                          self.visibleRect.contains(self.convert(event.locationInWindow, from: nil)) else { return false }
                    return self.presentMenu(event)
                }
                return handled ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func presentMenu(_ event: NSEvent) -> Bool {
            guard let descriptor = descriptorAt?(convert(event.locationInWindow, from: nil)) else { return false }
            pendingDescriptor = descriptor

            let menu = NSMenu()
            let detailsItem = NSMenuItem(title: String(localized: "Show Details"), action: #selector(openDetails), keyEquivalent: "")
            detailsItem.target = self
            detailsItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
            menu.addItem(detailsItem)

            if descriptor.addRelationship != nil {
                let linkItem = NSMenuItem(
                    title: String(localized: "Add Relationship From Here…"),
                    action: #selector(addRelationship),
                    keyEquivalent: ""
                )
                linkItem.target = self
                linkItem.image = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil)
                menu.addItem(linkItem)
            }

            let editItem = NSMenuItem(title: descriptor.editTitle, action: #selector(editElement), keyEquivalent: "")
            editItem.target = self
            editItem.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
            menu.addItem(editItem)

            menu.addItem(.separator())

            let deleteItem = NSMenuItem(title: descriptor.deleteTitle, action: #selector(deleteElement), keyEquivalent: "")
            deleteItem.target = self
            deleteItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            menu.addItem(deleteItem)

            NSMenu.popUpContextMenu(menu, with: event, for: self)
            pendingDescriptor = nil
            return true
        }

        @objc private func openDetails() {
            let action = pendingDescriptor?.showDetails
            DispatchQueue.main.async { action?() }
        }

        @objc private func addRelationship() {
            let action = pendingDescriptor?.addRelationship
            DispatchQueue.main.async { action?() }
        }

        @objc private func editElement() {
            let action = pendingDescriptor?.edit
            DispatchQueue.main.async { action?() }
        }

        @objc private func deleteElement() {
            let action = pendingDescriptor?.delete
            DispatchQueue.main.async { action?() }
        }
    }
}
