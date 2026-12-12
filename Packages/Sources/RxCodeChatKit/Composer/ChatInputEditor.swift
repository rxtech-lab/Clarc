#if os(macOS)
import AppKit
import Carbon.HIToolbox
import RxCodeCore

@MainActor
public final class ChatInputEditor {
    public init() {}

    public func updateMentionChips(names: [String]) {
        mentionChips?.horizontalInset = 0.75
        mentionChips?.mentions = MCPServerMentions(names: names, chatMentions: true)
    }

    public private(set) weak var textView: NSTextView?
    private(set) weak var mentionChips: MCPMentionChipBackground?
    private var mentionArrowMonitor: Any?

    func startMentionArrowNavigation(onMove: @escaping (Int) -> Bool) {
        stopMentionArrowNavigation()
        // The shared editor exposes callbacks for vertical movement. Intercept
        // horizontal arrows here only while the composer picker owns navigation.
        mentionArrowMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let step: Int
            switch Int(event.keyCode) {
            case kVK_LeftArrow: step = -1
            case kVK_RightArrow: step = 1
            default: return event
            }
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let editor = self?.textView,
                  let window = editor.window,
                  event.window === window, window.firstResponder === editor,
                  !editor.hasMarkedText(), editor.selectedRange().length == 0
            else { return event }
            return onMove(step) ? nil : event
        }
    }

    func stopMentionArrowNavigation() {
        guard let mentionArrowMonitor else { return }
        NSEvent.removeMonitor(mentionArrowMonitor)
        self.mentionArrowMonitor = nil
    }

    public func attach(to editor: NSTextView, serverNames: [String]) {
        textView = editor
        guard let clip = editor.superview else { return }
        let chips = MCPMentionChipBackground()
        chips.editor = editor
        chips.mentions = MCPServerMentions(names: serverNames)
        chips.setAccessibilityElement(false)
        chips.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(chips, positioned: .below, relativeTo: editor)
        NSLayoutConstraint.activate([
            chips.leadingAnchor.constraint(equalTo: editor.leadingAnchor),
            chips.trailingAnchor.constraint(equalTo: editor.trailingAnchor),
            chips.topAnchor.constraint(equalTo: editor.topAnchor),
            chips.bottomAnchor.constraint(equalTo: editor.bottomAnchor)
        ])
        mentionChips = chips
    }
}

/// Paints behind the editor so selection, copy, IME, and attachment chips all use the original text.
final class MCPMentionChipBackground: NSView {
    weak var editor: NSTextView?
    var horizontalInset: CGFloat = 2
    var mentions = MCPServerMentions(names: []) { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, let layout = editor.layoutManager, let container = editor.textContainer else { return }
        let accent = NSColor(ClaudeTheme.accent)
        accent.withAlphaComponent(0.18).setFill()
        accent.withAlphaComponent(0.45).setStroke()
        let origin = editor.textContainerOrigin
        let inset = horizontalInset
        for range in mentions.ranges(in: editor.string) {
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                           in: container) { rect, _ in
                let bounds = rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -inset, dy: 0.5)
                guard bounds.intersects(dirtyRect) else { return }
                let chip = NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5)
                chip.fill()
                chip.lineWidth = 0.75
                chip.stroke()
            }
        }
    }
}
#endif
