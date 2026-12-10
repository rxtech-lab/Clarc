import RxCodeCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct TranscriptMessageStop: Identifiable {
    let id: String
    let row: Int

    static func stops(in items: [ChatTranscriptListItem]) -> [Self] {
        // MessageList keeps the first occurrence of each ID before assigning
        // native row indexes. Accessories and tool groups each occupy a row.
        var seen = Set<String>()
        var stops: [Self] = []
        for item in items where seen.insert(item.id).inserted {
            if item.isUserMessage {
                stops.append(Self(id: item.id, row: seen.count - 1))
            }
        }
        return stops
    }
}

@Observable
final class TranscriptMessageNavigation {
    @ObservationIgnored lazy var surface = TranscriptScrollSurface { [weak self] row, atBottom in
        self?.scheduleScrollUpdate(to: row, atBottom: atBottom)
    }

    private(set) var isVisible = false
    private(set) var visibleRow = 0
    struct ReadingPosition: Equatable {
        let latestUserID: String?
        let reservedTailHeight: CGFloat
        let releasesPin: Bool
    }
    private var readingPosition: ReadingPosition?
    @ObservationIgnored private var latestUserID: String?
    @ObservationIgnored private var bottomBinding: Binding<Bool>?
    @ObservationIgnored var showsSlider = true
    @ObservationIgnored private var isInteracting = false
    @ObservationIgnored private var hideTimer: Timer?
    @ObservationIgnored private var pendingScrollUpdate: Task<Void, Never>?

    private func scheduleScrollUpdate(to row: Int, atBottom: Bool) {
        pendingScrollUpdate?.cancel()
        // Native scroll notifications can arrive during a SwiftUI update.
        pendingScrollUpdate = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            pendingScrollUpdate = nil
            userDidScroll(to: row, atBottom: atBottom)
        }
    }

    func userDidScroll(to row: Int, atBottom: Bool) {
        guard !isInteracting else { return }
        // A deliberate scroll away from the end releases bottom-follow even
        // inside the native list's near-bottom tolerance.
        if atBottom {
            followLatest()
        } else if readingPosition == nil {
            // Keep the existing scroll range when releasing a short turn's
            // pin. Removing its spacer would clamp the reader back to the end.
            let inset = surface.reservedTailHeight
            readingPosition = ReadingPosition(latestUserID: latestUserID, reservedTailHeight: inset, releasesPin: inset > 0)
        }
        if let bottomBinding, bottomBinding.wrappedValue != atBottom {
            bottomBinding.wrappedValue = atBottom
        }
        guard showsSlider else { return }
        visibleRow = atBottom ? .max : row
        isVisible = true
        scheduleHide()
    }

    func readingPosition(for latestUserID: String?) -> ReadingPosition? {
        guard readingPosition?.latestUserID == latestUserID else { return nil }
        return readingPosition
    }

    func followLatest() {
        readingPosition = nil
    }

    func select(row: Int, latestUserID: String) -> Bool {
        pendingScrollUpdate?.cancel()
        pendingScrollUpdate = nil
        readingPosition = ReadingPosition(latestUserID: latestUserID, reservedTailHeight: 0, releasesPin: true)
        visibleRow = row
        scheduleHide()
        return surface.scroll(toRow: row)
    }

    func setInteracting(_ interacting: Bool) {
        isInteracting = interacting
        if interacting {
            hideTimer?.invalidate()
            hideTimer = nil
        } else if isVisible {
            scheduleHide()
        }
    }

    func reset(latestUserID: String? = nil, isAtBottom: Binding<Bool>? = nil) {
        pendingScrollUpdate?.cancel()
        pendingScrollUpdate = nil
        hideTimer?.invalidate()
        hideTimer = nil
        isInteracting = false
        isVisible = false
        visibleRow = 0
        self.latestUserID = latestUserID
        bottomBinding = isAtBottom
        followLatest()
    }

    private func scheduleHide() {
        guard !isInteracting else { return }
        let deadline = Date.now.addingTimeInterval(1)
        if let hideTimer {
            hideTimer.fireDate = deadline
            return
        }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isVisible = false
                self?.hideTimer = nil
            }
        }
        hideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

struct TranscriptMessageSliderOverlay: View {
    let items: [ChatTranscriptListItem]
    let navigation: TranscriptMessageNavigation
    let isPinned: Bool
    let onSelect: (Int) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        // Index the loaded messages only while the slider is in use. The
        // slider observes row changes independently of the transcript.
        let shown = isPinned || navigation.isVisible || voiceOver
        ZStack(alignment: .trailing) {
            if shown {
                let stops = TranscriptMessageStop.stops(in: items)
                if !stops.isEmpty {
                    slider(for: stops)
                        .frame(width: hitWidth)
                        .frame(maxHeight: min(280, max(52, CGFloat(stops.count - 1) * 20 + 20)))
                        .padding(.vertical, 8)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .trailing)))
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: shown)
        .allowsHitTesting(shown && !isPinned)
    }

    @ViewBuilder
    private func slider(for stops: [TranscriptMessageStop]) -> some View {
        let slider = TranscriptMessageSlider(stops: stops, navigation: navigation, isPinned: isPinned, onSelect: onSelect)
        #if os(macOS)
        if isPinned {
            slider.disabled(true).opacity(0.55)
        } else {
            TranscriptSliderScrollHost(content: slider, surface: navigation.surface)
        }
        #else
        slider
        #endif
    }

    private var hitWidth: CGFloat {
        #if os(macOS)
        24
        #else
        44
        #endif
    }
}

private struct TranscriptMessageSlider: View {
    let stops: [TranscriptMessageStop]
    let navigation: TranscriptMessageNavigation
    let isPinned: Bool
    let onSelect: (Int) -> Void

    @GestureState private var dragging = false
    @State private var dragID: String?

    private var currentIndex: Int {
        if isPinned { return stops.count - 1 }
        if let dragID, let index = stops.firstIndex(where: { $0.id == dragID }) { return index }
        let row = navigation.visibleRow
        return stops.lastIndex { $0.row <= row } ?? 0
    }

    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 10
            let travel = max(1, geometry.size.height - 2 * inset)
            let fraction = stops.count == 1 ? 0.5 : CGFloat(currentIndex) / CGFloat(stops.count - 1)
            let trackX = geometry.size.width - 10

            ZStack(alignment: .topTrailing) {
                #if os(macOS)
                // Group nearby messages into marks while keeping every message selectable.
                let markCount = min(stops.count, Int(travel / 10) + 1)
                let activeMark = Int((fraction * CGFloat(markCount - 1)).rounded())
                ForEach(0..<markCount, id: \.self) { index in
                    let markFraction = markCount == 1 ? 0.5 : CGFloat(index) / CGFloat(markCount - 1)
                    let active = index == activeMark
                    Capsule()
                        .fill(active ? ClaudeTheme.accent : ClaudeTheme.textTertiary)
                        .frame(width: active ? 16 : 9, height: active ? 3 : 2)
                        .overlay(alignment: .leading) {
                            if active { dragLabel }
                        }
                        .position(x: trackX, y: inset + travel * markFraction)
                }
                #else
                Capsule()
                    .fill(ClaudeTheme.textTertiary.opacity(0.45))
                    .frame(width: 3, height: travel)
                    .position(x: trackX, y: inset + travel / 2)
                if stops.count > 1, travel / CGFloat(stops.count - 1) >= 10 {
                    ForEach(stops.indices, id: \.self) { index in
                        Capsule()
                            .fill(ClaudeTheme.textTertiary)
                            .frame(width: 7, height: 2)
                            .position(x: trackX, y: inset + travel * CGFloat(index) / CGFloat(stops.count - 1))
                    }
                }
                Capsule()
                    .fill(ClaudeTheme.accent)
                    .frame(width: dragging ? 8 : 6, height: 20)
                    .overlay(alignment: .leading) {
                        dragLabel
                    }
                    .position(x: trackX, y: inset + travel * fraction)
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { value in
                        let fraction = min(1, max(0, (value.location.y - inset) / travel))
                        let index = Int((fraction * CGFloat(stops.count - 1)).rounded())
                        let stop = stops[index]
                        guard stop.id != dragID else { return }
                        navigation.setInteracting(true)
                        dragID = stop.id
                        onSelect(stop.row)
                    }
                    .onEnded { _ in endDrag() }
            )
        }
        .onChange(of: dragging) { _, active in
            if !active { endDrag() }
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: dragID) { _, new in new != nil }
        #else
        .help("Jump between your messages")
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("user-message-slider")
        .accessibilityLabel("Your messages")
        .accessibilityValue("Message \(currentIndex + 1) of \(stops.count)")
        .accessibilityAdjustableAction { direction in
            guard !isPinned else { return }
            switch direction {
            case .increment: onSelect(stops[min(stops.count - 1, currentIndex + 1)].row)
            case .decrement: onSelect(stops[max(0, currentIndex - 1)].row)
            @unknown default: break
            }
        }
    }

    @ViewBuilder
    private var dragLabel: some View {
        if dragID != nil {
            Text("\(currentIndex + 1) of \(stops.count)")
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .fixedSize()
                .alignmentGuide(.leading) { $0.width + 8 }
                .allowsHitTesting(false)
        }
    }

    private func endDrag() {
        dragID = nil
        navigation.setInteracting(false)
    }
}

#if os(macOS)
/// The slider sits above the native scroll view, outside its responder chain.
/// Keep mouse and trackpad scrolling on the transcript even over the slider.
private struct TranscriptSliderScrollHost<Content: View>: NSViewRepresentable {
    let content: Content
    let surface: TranscriptScrollSurface

    func makeNSView(context: Context) -> HostingView {
        let view = HostingView(rootView: AnyView(content.environment(\.self, context.environment)))
        view.sizingOptions = []
        view.surface = surface
        return view
    }

    func updateNSView(_ view: HostingView, context: Context) {
        view.rootView = AnyView(content.environment(\.self, context.environment))
        view.surface = surface
    }

    final class HostingView: NSHostingView<AnyView> {
        weak var surface: TranscriptScrollSurface?

        override func scrollWheel(with event: NSEvent) {
            surface?.scrollWheel(with: event)
        }
    }
}
#endif
