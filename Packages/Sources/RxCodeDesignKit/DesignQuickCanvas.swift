#if os(macOS)
import AppKit
import SwiftUI
import RxCodeCore

public struct DesignQuickCanvas<Annotation: View>: View {
    let runtime: DesignRuntime
    let device: DesignDevice
    let rotated: Bool
    let appearance: ColorScheme
    let interaction: DesignInteraction
    let selectedID: String?
    @Binding var commenting: String?
    let select: (String) -> Void
    let annotation: (String) -> Annotation
    @State private var hover: String?

    public init(runtime: DesignRuntime, device: DesignDevice, rotated: Bool, appearance: ColorScheme,
                interaction: DesignInteraction, selectedID: String?, commenting: Binding<String?>,
                select: @escaping (String) -> Void, @ViewBuilder annotation: @escaping (String) -> Annotation) {
        self.runtime = runtime
        self.device = device
        self.rotated = rotated
        self.appearance = appearance
        self.interaction = interaction
        self.selectedID = selectedID
        _commenting = commenting
        self.select = select
        self.annotation = annotation
    }

    public var body: some View {
        GeometryReader { available in
            let size = rotated ? CGSize(width: device.size.height, height: device.size.width) : device.size
            let scale = max(0.05, min(1, (available.size.width - 32) / size.width, (available.size.height - 32) / size.height))
            VStack(spacing: 0) {
                if device == .mac {
                    HStack(spacing: 6) {
                        ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0).frame(width: 11, height: 11) }
                        Spacer()
                    }.padding(10).background(.bar)
                }
                DesignRenderer(runtime: runtime)
                    .font(device == .mac ? .body : .system(size: 17))
                    .overlayPreferenceValue(DesignNodeFrames.self) { anchors in
                        GeometryReader { geometry in
                            let visible = anchors.filter { $0.sheet == (runtime.sheet != nil) }
                            ZStack(alignment: .topLeading) {
                                ForEach(visible.filter { $0.id == selectedID || $0.id == hover }, id: \.id) { anchor in
                                    let rect = geometry[anchor.bounds]
                                    RoundedRectangle(cornerRadius: 4).strokeBorder(.tint, lineWidth: anchor.id == selectedID ? 2 : 1)
                                        .frame(width: rect.width, height: rect.height)
                                        .popover(
                                            isPresented: Binding(get: { commenting == anchor.id }, set: { if !$0 { commenting = nil } }),
                                            attachmentAnchor: .point(.top),
                                            arrowEdge: .top
                                        ) {
                                            annotation(anchor.id)
                                        }
                                        .position(x: rect.midX, y: rect.midY)
                                        .allowsHitTesting(false)
                                }
                                DesignCanvasPointer(interaction: interaction, hover: { point in
                                    hover = point.flatMap { pick($0, from: visible, in: geometry) }
                                }, select: { point in
                                    if let id = pick(point, from: visible, in: geometry) { select(id) }
                                })
                            }
                        }
                    }
            }
            .padding(.top, device == .mac ? 0 : 14)
            .padding(.bottom, device == .mac ? 0 : 9)
            .frame(width: size.width, height: size.height)
            .background(.background)
            .overlay {
                if device == .foldable {
                    Rectangle().fill(.secondary.opacity(0.22)).frame(width: 2).allowsHitTesting(false)
                        .accessibilityElement(children: .ignore).accessibilityLabel("Fold")
                        .accessibilityIdentifier("design-canvas-hinge")
                }
            }
            .clipShape(.rect(cornerRadius: device == .mac ? 12 : 30))
            .overlay { RoundedRectangle(cornerRadius: device == .mac ? 12 : 30).strokeBorder(.secondary.opacity(0.55), lineWidth: 3).allowsHitTesting(false) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("design-canvas-frame")
            .environment(\.designDevice, device)
            .environment(\.colorScheme, appearance)
            .foregroundStyle(.primary)
            .scaleEffect(scale).frame(width: size.width * scale, height: size.height * scale)
            .position(x: available.size.width / 2, y: available.size.height / 2)
        }
    }

    private func pick(_ point: CGPoint, from anchors: [DesignNodeAnchor], in geometry: GeometryProxy) -> String? {
        anchors.filter { geometry[$0.bounds].contains(point) }.max { left, right in
            if left.depth != right.depth { return left.depth < right.depth }
            let a = geometry[left.bounds], b = geometry[right.bounds]
            return a.width * a.height > b.width * b.height
        }?.id
    }
}

/// A local event monitor intercepts selection before a native control acts. Scrolling and normal interaction pass through.
private struct DesignCanvasPointer: NSViewRepresentable {
    let interaction: DesignInteraction
    let hover: (CGPoint?) -> Void
    let select: (CGPoint) -> Void
    func makeNSView(context: Context) -> PointerView { PointerView() }
    func updateNSView(_ view: PointerView, context: Context) {
        view.interaction = interaction
        view.hover = hover
        view.select = select
    }
    static func dismantleNSView(_ view: PointerView, coordinator: ()) { view.stop() }

    final class PointerView: NSView {
        var interaction = DesignInteraction.select
        var hover: ((CGPoint?) -> Void)?
        var select: ((CGPoint) -> Void)?
        private var monitor: Any?
        private var tracking: NSTrackingArea?
        private var captured = false
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            tracking = area
            addTrackingArea(area)
        }
        override func mouseMoved(with event: NSEvent) {
            hover?(interaction == .select ? convert(event.locationInWindow, from: nil) : nil)
        }
        override func mouseExited(with event: NSEvent) { hover?(nil) }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown]) { [weak self] event in
                guard let self, let window, event.window === window else { return event }
                let point = convert(event.locationInWindow, from: nil)
                let inside = visibleRect.contains(point)
                // A right-click comments on the element in either mode.
                if event.type == .rightMouseDown {
                    guard inside else { return event }
                    select?(point)
                    return nil
                }
                if event.type == .leftMouseDown {
                    captured = inside && (interaction == .select || event.modifierFlags.contains(.option))
                    if captured { select?(point); return nil }
                } else if captured {
                    captured = false
                    return nil
                }
                return event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }
    }
}
#endif

