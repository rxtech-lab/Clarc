import RxCodeCore
import SwiftUI
import Testing
import ViewInspector
@testable import RxCodeChatKit

@Suite(.serialized)
@MainActor
struct TranscriptMessageSliderTests {
    @Test func stopsMatchNativeRowsAfterGroupingDeduplicationAndPaging() throws {
        let first = ChatTranscriptListItem.message(ChatMessage(role: .user, content: "First"))
        let second = ChatTranscriptListItem.message(ChatMessage(role: .user, content: "Second"))
        let toolGroup = try #require(ChatTranscriptListItem.transientGroup([ChatMessage(role: .assistant, content: "Tool")]))
        let accessory = ChatTranscriptListItem.accessory(.init(id: "loading", kind: .loadingPrevious))
        let reply = ChatTranscriptListItem.message(ChatMessage(role: .assistant, content: "Reply"))
        let rows = [accessory, first, toolGroup, first, reply, second]
        let stops = TranscriptMessageStop.stops(in: rows)
        #expect(stops.map(\.id) == [first.id, second.id])
        #expect(stops.map(\.row) == [1, 4])

        let earlier = ChatTranscriptListItem.message(ChatMessage(role: .user, content: "Earlier"))
        #expect(TranscriptMessageStop.stops(in: [earlier] + rows).map(\.row) == [0, 2, 5])
        #expect(TranscriptMessageStop.stops(in: [accessory, reply]).isEmpty)
    }

    #if os(macOS)
    @Test func scrollingInvalidatesTheVisibleDocument() {
        _ = NSApplication.shared
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 440, height: 340))
        let table = RedrawTrackingTable()
        scroll.documentView = table
        table.frame.size = CGSize(width: 440, height: 1_200)
        let clip = scroll.contentView
        // Deliver bounds changes explicitly, so the AppKit scroll operation's
        // own invalidations cannot satisfy the transcript's redraw assertion.
        clip.postsBoundsChangedNotifications = false
        let surface = TranscriptScrollSurface { _, _ in }
        surface.attach(to: table)

        for offset in [400.0, 200.0] {
            clip.scroll(to: CGPoint(x: 0, y: offset))
            table.invalidatedRects.removeAll()
            NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
            #expect(abs(clip.documentVisibleRect.minY - offset) < 0.5)
            #expect(table.invalidatedRects.contains(clip.documentVisibleRect))
        }
    }

    @Test func multilineUserCardFitsItsTranscriptCell() async throws {
        _ = NSApplication.shared
        let model = SliderTestModel()
        let prompt = Array(repeating: "A paragraph of the pull request description.", count: 9)
            .joined(separator: "\n\n")
        model.items = [.message(ChatMessage(role: .user, content: prompt))]
        let host = NSHostingView(rootView: SliderTestChat(model: model).environment(ChatBridge()))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 540),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func cardFits(containing phrase: String) -> Bool {
            guard let table = findView(NSTableView.self, in: host), table.numberOfRows == 2,
                  let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: false),
                  let text = findView(NSTextView.self, in: cell), text.string.contains(phrase) else { return false }
            let rect = text.convert(text.bounds, to: table)
            let row = table.rect(ofRow: 0)
            return rect.height > 80 && row.contains(rect.insetBy(dx: 0, dy: -14))
        }
        try #require(await waitForLayout(in: host) { cardFits(containing: "description") })
        let replacement = prompt.replacingOccurrences(of: "description", with: "summary")
        model.items = [.message(ChatMessage(role: .user, content: replacement))]
        #expect(try await waitForLayout(in: host) { cardFits(containing: "summary") })
    }

    @Test func pinnedSliderShowsItsMarksWhileIdleAndIgnoresInput() throws {
        let navigation = TranscriptMessageNavigation()
        let overlay = TranscriptMessageSliderOverlay(
            items: SliderTestModel().items, navigation: navigation, isPinned: true
        ) { _ in Issue.record("The pinned slider moved the transcript.") }

        #expect(!navigation.isVisible)
        let slider = try overlay.inspect().find(viewWithAccessibilityIdentifier: "user-message-slider")
        #expect(slider.isDisabled())
        #expect(!slider.allowsHitTesting())
    }

    @Test(arguments: [false, true])
    func agentConversationOpensAtBottom(loadsFromDisk: Bool) async throws {
        _ = NSApplication.shared
        let bridge = ChatBridge()
        let state = WindowState()
        state.currentSessionId = "agent-scroll-test"
        let messages = (1...30).flatMap { turn in
            [ChatMessage(role: .user, content: "Question \(turn)"),
             ChatMessage(role: .assistant, content: "Reply \(turn)", isResponseComplete: true)]
        }
        bridge.isLoadingFromDisk = loadsFromDisk
        if !loadsFromDisk { bridge.messages = messages }
        let host = NSHostingView(rootView: MessageListView()
            .environment(bridge)
            .environment(state)
            .environment(\.isAgentConversation, true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 340),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        if loadsFromDisk {
            try #require(await waitForLayout(in: host) { findView(NSTableView.self, in: host) != nil })
            bridge.messages = messages
            bridge.isLoadingFromDisk = false
        }

        try #require(await waitForLayout(in: host) {
            guard let table = findView(NSTableView.self, in: host), let clip = table.enclosingScrollView?.contentView else {
                return false
            }
            return table.numberOfRows == messages.count + 2 && clip.bounds.height > 0
                && table.bounds.height > clip.bounds.height
        })
        let table = try #require(findView(NSTableView.self, in: host))
        let clip = try #require(table.enclosingScrollView?.contentView)
        #expect(table.rect(ofRow: table.numberOfRows - 1).height >= 16,
                "The transcript should leave space below the last reply.")
        func isAtBottom() -> Bool { clip.documentVisibleRect.maxY >= table.bounds.maxY - 2 }
        #expect(isAtBottom(),
                "The first populated layout should show the last message.")
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(16))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try #require(isAtBottom(), "Measuring the opening rows should keep the latest message in view.")
        }
    }

    @Test func agentMessagesAnimateWhileStreaming() async throws {
        _ = NSApplication.shared
        let model = SliderTestModel()
        let host = NSHostingView(rootView: SliderTestChat(model: model)
            .environment(ChatBridge())
            .environment(WindowState())
            .environment(\.isAgentConversation, true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 340),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        try #require(await waitForLayout(in: host) {
            guard let table = findView(NSTableView.self, in: host), let clip = table.enclosingScrollView?.contentView else {
                return false
            }
            return table.numberOfRows == model.items.count + 1 && clip.bounds.minY > 0
                && clip.documentVisibleRect.maxY >= table.bounds.maxY - 2
        })
        let table = try #require(findView(NSTableView.self, in: host))
        let clip = try #require(table.enclosingScrollView?.contentView)

        for role: Role in [.user, .assistant] {
            let startingOffset = clip.bounds.minY
            let message = String(repeating: "A new line in the transcript.\n", count: 5)
            model.items.append(.message(ChatMessage(role: role, content: message)))

            try #require(await waitForLayout(in: host) {
                table.numberOfRows == model.items.count + 1 && clip.bounds.minY > startingOffset + 2
            })
            #expect(clip.documentVisibleRect.maxY < table.bounds.maxY - 2,
                    "The scroll should pass through an intermediate offset after inserting a \(role) message.")
            try #require(await waitForLayout(in: host) {
                clip.documentVisibleRect.maxY >= table.bounds.maxY - 2
            })
        }

        let last = try #require(model.items.last)
        guard case .message(var reply) = last.kind else {
            Issue.record("Expected the assistant reply to be the last row.")
            return
        }
        let replyOffset = clip.bounds.minY
        reply.appendText(String(repeating: "\nMore streamed text.", count: 5))
        model.items[model.items.count - 1] = .message(reply)
        try #require(await waitForLayout(in: host) { clip.bounds.minY > replyOffset + 2 })
        #expect(clip.documentVisibleRect.maxY < table.bounds.maxY - 2,
                "Growth in the existing reply should animate as well.")
        try #require(await waitForLayout(in: host) {
            clip.documentVisibleRect.maxY >= table.bounds.maxY - 2
        })

        // Allow the animation to reach its exact endpoint before simulating
        // a separate gesture with a direct clip-view offset change.
        try await Task.sleep(for: .milliseconds(100))
        let scroll = try #require(table.enclosingScrollView)
        let readingOffset = clip.bounds.minY - 60
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        clip.scroll(to: CGPoint(x: 0, y: readingOffset))
        scroll.reflectScrolledClipView(clip)
        try #require(await waitForLayout(in: host) { !model.isAtBottom })
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)

        model.items.append(.message(ChatMessage(role: .assistant, content: "Another reply")))
        try #require(await waitForLayout(in: host) { table.numberOfRows == model.items.count + 1 })
        try await Task.sleep(for: .milliseconds(550))
        #expect(abs(clip.bounds.minY - readingOffset) < 2,
                "New replies should preserve the reader's position in history.")
    }

    @Test(arguments: [false, true], [1, 12])
    func ordinaryScrollSurvivesTurnCompletion(endsInError: Bool, replyCount: Int) async throws {
        _ = NSApplication.shared
        let bridge = ChatBridge()
        let state = WindowState()
        state.currentSessionId = "scroll-test"
        bridge.messages = (1...12).flatMap { turn in
            [ChatMessage(role: .user, content: "Question \(turn)"),
             ChatMessage(role: .assistant, content: "Reply \(turn)", isResponseComplete: true)]
        }
        bridge.messages.append(ChatMessage(role: .user, content: "One more question"))
        for part in 1...replyCount {
            bridge.messages.append(ChatMessage(role: .assistant, content: "Output \(part)", isStreaming: part == replyCount))
        }
        bridge.isStreaming = true
        let host = NSHostingView(rootView: MessageListView().environment(bridge).environment(state))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 340),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let table = try #require(await waitForScrollableTable(in: host))
        let scroll = try #require(table.enclosingScrollView)
        let clip = scroll.contentView
        try await Task.sleep(for: .milliseconds(350))
        try #require(await waitForLayout(in: host) {
            abs(clip.documentVisibleRect.maxY - table.bounds.maxY) < 2
        })
        // A small trackpad scroll can leave the latest turn in view while the
        // reader is already moving toward history.
        let target = clip.bounds.minY - 110
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        clip.scroll(to: CGPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(clip)
        center.post(name: NSView.boundsDidChangeNotification, object: clip)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        #expect(abs(clip.bounds.minY - target) < 2)
        // Let the transcript apply the deferred native scroll update before the turn ends.
        try #require(await waitForLayout(in: host) { sliderTakesPointer(in: host, over: scroll) })
        let readingOffset = clip.bounds.minY
        let visibleRow = table.row(at: CGPoint(x: clip.bounds.midX, y: readingOffset))
        try #require(visibleRow >= 0)
        let offsetInRow = readingOffset - table.rect(ofRow: visibleRow).minY

        let reply = bridge.messages.count - 1
        bridge.messages[reply].isStreaming = false
        if endsInError {
            bridge.messages.append(ChatMessage(role: .assistant, content: "Request failed", isError: true))
        } else {
            bridge.messages[reply].isResponseComplete = true
        }
        bridge.isStreaming = false
        try #require(await waitForLayout(in: host) {
            table.numberOfRows == bridge.messages.count + 2
        })
        try await Task.sleep(for: .milliseconds(450))
        // AppKit measures rows above the viewport as they are realized.
        let rowOffset = table.rect(ofRow: visibleRow).minY + offsetInRow
        let expectedOffset = min(rowOffset, table.bounds.height - clip.bounds.height)
        #expect(abs(clip.bounds.minY - expectedOffset) < 2,
                "Finishing a turn must keep the same part of the message in view. Expected \(expectedOffset), got \(clip.bounds.minY).")
        let beforeWheel = clip.bounds.minY
        let point = host.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), from: scroll)
        try scrollWheel(4, at: point, in: host)
        #expect(try await waitForLayout(in: host) { clip.bounds.minY < beforeWheel },
                "A wheel notch should scroll a settled thread.")
        let earlier = clip.bounds.minY
        try scrollWheel(-4, at: point, in: host)
        #expect(try await waitForLayout(in: host) { clip.bounds.minY > earlier })
    }

    /// A gradual trackpad scroll away from a short pinned live turn must stay
    /// in history while the turn keeps streaming.
    @Test func gradualScrollAwayFromPinnedTurnSurvivesStreaming() async throws {
        _ = NSApplication.shared
        let bridge = ChatBridge()
        let state = WindowState()
        state.currentSessionId = "pinned-scroll-test"
        bridge.messages = (1...8).flatMap { turn in
            [ChatMessage(role: .user, content: "Question \(turn)"),
             ChatMessage(role: .assistant, content: String(repeating: "Reply \(turn) line.\n", count: 6),
                         isResponseComplete: true)]
        }
        bridge.messages.append(ChatMessage(role: .user, content: String(repeating: "Resume the interrupted job. ", count: 8)))
        bridge.messages.append(ChatMessage(role: .assistant, content: "Checking status", isStreaming: true))
        bridge.isStreaming = true
        bridge.streamingStartDate = Date()
        let host = NSHostingView(rootView: MessageListView().environment(bridge).environment(state))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 520, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let table = try #require(await waitForScrollableTable(in: host))
        let scroll = try #require(table.enclosingScrollView)
        let clip = scroll.contentView
        try await Task.sleep(for: .milliseconds(400))
        try #require(await waitForLayout(in: host) {
            abs(clip.documentVisibleRect.maxY - table.bounds.maxY) < 2
                && table.rect(ofRow: table.numberOfRows - 1).height > 40
        }, "The short live turn should rest at the top with reserved space below it.")

        var tick = 0
        func stream() {
            tick += 1
            bridge.liveOutputTokens = tick * 37
            let reply = bridge.messages.count - 1
            if tick.isMultiple(of: 3) {
                bridge.messages[reply].appendText(" .")
            }
        }

        // Scroll up the way a trackpad does: many small offsets in one live
        // scroll, with layout and stream updates landing between them.
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for _ in 0..<16 {
            var target = clip.bounds
            target.origin.y -= 14
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            center.post(name: NSView.boundsDidChangeNotification, object: clip)
            stream()
            for _ in 0..<2 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        let readingOffset = clip.bounds.minY
        try #require(clip.documentVisibleRect.maxY < table.bounds.maxY - 100,
                     "The gesture should have moved away from the live turn. Offset \(readingOffset).")

        for _ in 0..<40 {
            stream()
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            try #require(abs(clip.bounds.minY - readingOffset) < 2,
                         "Streaming must not pull the reader back to the pinned turn. Expected \(readingOffset), got \(clip.bounds.minY).")
        }
    }

    /// Overscrolling past the end of a pinned live turn and springing back
    /// must leave the turn pinned.
    @Test func elasticBounceAtPinnedTurnKeepsItPinned() async throws {
        _ = NSApplication.shared
        let bridge = ChatBridge()
        let state = WindowState()
        state.currentSessionId = "pinned-bounce-test"
        let prompt = (1...3).map { "\($0). " + String(repeating: "Improve the image loading screen. ", count: 5) }
            .joined(separator: "\n")
        bridge.messages = [
            ChatMessage(role: .user, content: prompt),
            ChatMessage(role: .assistant, content: "Tracing how agent messages render images.", isStreaming: true),
        ]
        bridge.isStreaming = true
        bridge.streamingStartDate = Date()
        let host = NSHostingView(rootView: MessageListView().environment(bridge).environment(state))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 520, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func tailHeight(_ table: NSTableView) -> CGFloat { table.rect(ofRow: table.numberOfRows - 1).height }
        let table = try #require(await waitForLayout(in: host) {
            guard let table = findView(NSTableView.self, in: host) else { return false }
            return findView(TranscriptScrollReader.Reader.self, in: table)?.surface != nil
                && table.numberOfRows >= 4 && tailHeight(table) > 120
        } ? findView(NSTableView.self, in: host) : nil)
        let scroll = try #require(table.enclosingScrollView)
        let clip = scroll.contentView
        try await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        let pinnedOffset = clip.bounds.minY
        let maxOffset = max(0, table.bounds.height - clip.bounds.height)
        try #require(abs(pinnedOffset - maxOffset) < 1, "The pinned turn should rest at the end.")

        let center = NotificationCenter.default
        for _ in 0..<3 {
            center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            // A trackpad swipe past the end rubber-bands, then springs back
            // to the end before the live scroll finishes.
            for overscroll in [10.0, 24, 36, 22, 9, 0] {
                clip.setBoundsOrigin(CGPoint(x: 0, y: maxOffset + overscroll))
                center.post(name: NSView.boundsDidChangeNotification, object: clip)
                bridge.liveOutputTokens += 11
                for _ in 0..<2 {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    try await Task.sleep(for: .milliseconds(16))
                }
            }
            center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        #expect(abs(clip.bounds.minY - pinnedOffset) < 2,
                "The bounce should return to the pinned turn. Expected \(pinnedOffset), got \(clip.bounds.minY).")

        // A pinned turn gives up reserved space as its reply grows. A released
        // one keeps that space fixed below the reply.
        let reservedBefore = tailHeight(table)
        bridge.messages[1].appendText("\n" + String(repeating: "More streamed output for the reply.\n", count: 4))
        #expect(try await waitForLayout(in: host) { tailHeight(table) < reservedBefore - 30 },
                "The live turn should still be pinned after the bounce. Reserved \(reservedBefore), now \(tailHeight(table)).")
    }

    @Test(arguments: [true, false])
    func scrollingRespectsMessageSliderVisibility(showsSlider: Bool) async throws {
        _ = NSApplication.shared
        let model = SliderTestModel()
        if showsSlider {
            // Fill the viewport with the live reply so the slider can receive a wheel event at the bottom.
            for part in 1...12 {
                model.items.append(.message(ChatMessage(role: .assistant, content: "Reply segment \(part)")))
            }
        }
        let host = NSHostingView(rootView: SliderTestChat(model: model)
            .environment(ChatBridge())
            .environment(\.showsTranscriptMessageSlider, showsSlider)
            .transaction { $0.disablesAnimations = true })
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let table = try #require(await waitForScrollableTable(in: host))
        let scroll = try #require(table.enclosingScrollView)
        try await Task.sleep(for: .milliseconds(350))
        let middle = sliderPoint(in: host)
        try #require(!sliderTakesPointer(in: host, over: scroll))

        // Move just a few points from the pinned live turn. The slider must be
        // able to detach from that turn even while the list is still near bottom.
        let clip = scroll.contentView
        let initialOffset = clip.bounds.minY
        let top = max(0, initialOffset - 12)
        func moveViewport(to y: CGFloat) {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            var target = clip.bounds
            target.origin.y = y
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            // AppKit may coalesce programmatic notifications. Deliver this
            // change while the live scroll is active, as a trackpad would.
            NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }
        moveViewport(to: top)
        if !showsSlider {
            #expect(clip.bounds.minY < initialOffset)
            #expect(!scroll.hasVerticalScroller)
            try #require(await waitForLayout(in: host) { !model.isAtBottom })
            model.isStreaming = false
            try await Task.sleep(for: .milliseconds(350))
            #expect(abs(clip.bounds.minY - top) < 2)
            #expect(!sliderTakesPointer(in: host, over: scroll))

            moveViewport(to: table.bounds.maxY)
            try #require(await waitForLayout(in: host) { model.isAtBottom })
            let idleOffset = clip.bounds.minY - 24
            moveViewport(to: idleOffset)
            try #require(await waitForLayout(in: host) { !model.isAtBottom })
            model.items.append(.message(ChatMessage(role: .assistant, content: "Request failed", isError: true)))
            try #require(await waitForLayout(in: host) { table.numberOfRows == model.items.count + 1 })
            try await Task.sleep(for: .milliseconds(350))
            #expect(abs(clip.bounds.minY - idleOffset) < 2)
            return
        }
        let appeared = try await waitForLayout(in: host) { sliderTakesPointer(in: host, over: scroll) }
        try #require(appeared, "The slider must receive the pointer over the trailing edge after scrolling.")
        moveViewport(to: table.bounds.maxY)
        try #require(await waitForLayout(in: host) { model.isAtBottom && sliderTakesPointer(in: host, over: scroll) })
        let beforeWheel = clip.bounds.minY
        try scrollWheel(1, at: middle, in: host)
        try #require(await waitForLayout(in: host) { !model.isAtBottom && clip.bounds.minY < beforeWheel },
                     "The first wheel notch over the marks must release bottom-follow.")
        model.items.append(.message(ChatMessage(role: .assistant, content: "Streaming update")))
        try #require(await waitForLayout(in: host) { table.numberOfRows == model.items.count + 1 })
        #expect(!model.isAtBottom && clip.bounds.minY < beforeWheel)
        let stops = TranscriptMessageStop.stops(in: model.items)
        let target = stops[stops.count / 2].row
        func selectedRowIsAligned() -> Bool {
            !model.isAtBottom && abs(clip.bounds.minY - table.rect(ofRow: target).minY) < 2
        }
        func send(_ type: NSEvent.EventType, at point: CGPoint) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: host.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
        }
        try send(.leftMouseDown, at: CGPoint(x: middle.x, y: middle.y - 64))
        // The slider must stay interactive past its one-second auto-hide interval.
        try await Task.sleep(for: .milliseconds(1100))
        #expect(sliderTakesPointer(in: host, over: scroll))
        try send(.leftMouseDragged, at: middle)
        try send(.leftMouseUp, at: middle)
        try #require(await waitForLayout(in: host, until: selectedRowIsAligned))

        model.items.append(.message(ChatMessage(role: .assistant, content: "More output")))
        // Row insertion and the subsequent height measurements run in separate layout passes.
        try #require(await waitForLayout(in: host) {
            table.numberOfRows == model.items.count + 1 && selectedRowIsAligned()
        })
        model.isStreaming = false
        try #require(await waitForLayout(in: host) { !sliderTakesPointer(in: host, over: scroll) && selectedRowIsAligned() })

        model.items.append(.message(ChatMessage(role: .user, content: "A new turn")))
        model.isStreaming = true
        try #require(await waitForLayout(in: host) {
            table.numberOfRows == model.items.count + 1 && model.isAtBottom
                && abs(clip.bounds.minY - table.rect(ofRow: model.items.count - 1).minY) < 40
        })
    }

    private func sliderPoint(in host: NSView) -> CGPoint {
        CGPoint(x: host.bounds.maxX - 10, y: host.bounds.midY)
    }

    private func sliderTakesPointer(in host: NSView, over scroll: NSScrollView) -> Bool {
        guard let hit = host.hitTest(sliderPoint(in: host)) else { return false }
        return !hit.isDescendant(of: scroll)
    }

    private func scrollWheel(_ lines: Int32, at point: CGPoint, in host: NSView) throws {
        let hit = try #require(host.hitTest(point))
        let window = try #require(host.window)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: lines, wheel2: 0, wheel3: 0))
        let screenPoint = window.convertPoint(toScreen: host.convert(point, to: nil))
        wheel.location = CGPoint(x: screenPoint.x, y: CGDisplayBounds(CGMainDisplayID()).height - screenPoint.y)
        hit.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
    }

    private func waitForScrollableTable(in host: NSView) async throws -> NSTableView? {
        let ready = try await waitForLayout(in: host) {
            guard let table = findView(NSTableView.self, in: host),
                  let clip = table.enclosingScrollView?.contentView, clip.bounds.minY >= 12 else { return false }
            return findView(TranscriptScrollReader.Reader.self, in: table)?.surface != nil
        }
        return ready ? findView(NSTableView.self, in: host) : nil
    }

    private func waitForLayout(in host: NSView, until ready: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            host.layoutSubtreeIfNeeded()
            host.window?.displayIfNeeded()
            if ready() { return true }
            try await Task.sleep(for: .milliseconds(16))
        } while ContinuousClock.now < deadline
        return false
    }

    private func findView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { findView(type, in: $0) }.first
    }
    #endif
}

#if os(macOS)
private final class RedrawTrackingTable: NSTableView {
    var invalidatedRects: [CGRect] = []

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        invalidatedRects.append(invalidRect)
        super.setNeedsDisplay(invalidRect)
    }
}

@MainActor @Observable
private final class SliderTestModel {
    var isAtBottom = true
    var isStreaming = true
    var items: [ChatTranscriptListItem] = (1...15).flatMap { turn in
        [.message(ChatMessage(role: .user, content: "Question \(turn)")),
         .message(ChatMessage(role: .assistant, content: "Reply \(turn)"))]
    }
}

private struct SliderTestChat: View {
    @Bindable var model: SliderTestModel

    var body: some View {
        ChatTranscriptList(items: model.items, isStreaming: model.isStreaming, isAtBottom: $model.isAtBottom) { _ in
            EmptyView()
        }
    }
}
#endif
