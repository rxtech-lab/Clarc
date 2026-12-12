import RxCodeCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

typealias MobileComposerHistoryAction = @MainActor (Bool) -> (@MainActor () -> Void)?

/// Multiline composer field that renders tracked `@project` mentions as chips.
///
/// SwiftUI's `TextField` can't style ranges of a plain `String` draft, so this
/// wraps a `UITextView`. The draft stays a plain `String`: the chips are drawn
/// behind the tracked mention ranges, and `ProjectMentionMatcher` keeps working
/// with UTF-16 offsets as before.
struct MobileMentionTextField: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let placeholder: String
    @Binding var text: String
    @Binding var selection: TextSelection?
    var mentions: [ProjectMentionSelection] = []
    var agentNames: [String] = []
    @Binding var isFocused: Bool
    let accessibilityIdentifier: String
    var historyAction: MobileComposerHistoryAction? = nil
    var photoAttachments: MobileAgentAttachmentDraft? = nil

    var body: some View {
        MobileMentionTextView(
            text: $text,
            selection: $selection,
            mentions: mentions,
            agentNames: agentNames,
            isFocused: $isFocused,
            maxLines: verticalSizeClass == .compact ? 3 : 6,
            placeholder: placeholder,
            accessibilityIdentifier: accessibilityIdentifier,
            historyAction: historyAction,
            photoAttachments: photoAttachments
        )
        .overlay(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(Color(uiColor: .placeholderText))
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct MobileMentionTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: TextSelection?
    let mentions: [ProjectMentionSelection]
    let agentNames: [String]
    @Binding var isFocused: Bool
    let maxLines: Int
    let placeholder: String
    let accessibilityIdentifier: String
    let historyAction: MobileComposerHistoryAction?
    let photoAttachments: MobileAgentAttachmentDraft?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> MentionChipTextView {
        let view = MentionChipTextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.font = MentionChipTextView.baseFont
        view.textColor = .label
        view.typingAttributes = MentionChipTextView.baseAttributes
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultHigh, for: .vertical)
        return view
    }

    func updateUIView(_ uiView: MentionChipTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.isApplyingUpdate = true
        defer { coordinator.isApplyingUpdate = false }

        uiView.accessibilityIdentifier = accessibilityIdentifier
        uiView.accessibilityLabel = placeholder
        uiView.historyAction = historyAction
        uiView.photoAttachments = photoAttachments

        // Never touch the text while an IME (e.g. Pinyin) is composing marked text.
        let isComposing = uiView.markedTextRange != nil
        var needsStyling = false
        if !isComposing, uiView.text != text {
            uiView.text = text
            needsStyling = true
        }
        let ranges = mentionRanges(in: uiView.text ?? "")
        if uiView.mentionRanges != ranges {
            uiView.mentionRanges = ranges
            needsStyling = true
        }
        if needsStyling { uiView.applyStyling() }

        if !isComposing,
           let desired = Self.nsRange(selection, in: text),
           desired != uiView.selectedRange,
           NSMaxRange(desired) <= uiView.textStorage.length {
            uiView.selectedRange = desired
        }

        if isFocused != uiView.isFirstResponder {
            // Keyboard changes can invalidate SwiftUI's safe area during this update.
            // Apply focus after the editor and its enclosing layout have been updated.
            DispatchQueue.main.async { [weak uiView, weak coordinator] in
                guard let uiView, let coordinator, uiView.window != nil else { return }
                if coordinator.parent.isFocused, !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                } else if !coordinator.parent.isFocused, uiView.isFirstResponder {
                    uiView.resignFirstResponder()
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MentionChipTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let lineHeight = MentionChipTextView.baseFont.lineHeight
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let maxHeight = ceil(lineHeight * CGFloat(maxLines))
        let needsScroll = fitting.height > maxHeight + 0.5
        if uiView.isScrollEnabled != needsScroll {
            DispatchQueue.main.async {
                uiView.isScrollEnabled = needsScroll
                if needsScroll { uiView.scrollRangeToVisible(uiView.selectedRange) }
            }
        }
        return CGSize(width: width, height: min(max(fitting.height, ceil(lineHeight)), maxHeight))
    }

    /// UTF-16 ranges of tracked mentions whose `@name` token is still intact in `text`.
    func mentionRanges(in text: String) -> [NSRange] {
        let string = text as NSString
        let projects: [NSRange] = mentions.compactMap { mention in
            guard let location = mention.utf16Location else { return nil }
            let token = "@" + mention.name
            let range = NSRange(location: location, length: (token as NSString).length)
            guard location >= 0, NSMaxRange(range) <= string.length,
                  string.substring(with: range).caseInsensitiveCompare(token) == .orderedSame else { return nil }
            return range
        }
        guard !agentNames.isEmpty else { return projects }
        let agents = MCPServerMentions(names: agentNames, chatMentions: true).ranges(in: text)
        return projects + agents.filter { agent in !projects.contains { NSIntersectionRange(agent, $0).length > 0 } }
    }

    static func nsRange(_ selection: TextSelection?, in text: String) -> NSRange? {
        guard let selection else { return nil }
        let range: Range<String.Index>
        switch selection.indices {
        case .selection(let selected):
            range = selected
        case .multiSelection(let set):
            guard let last = set.ranges.last else { return nil }
            range = last
        @unknown default:
            return nil
        }
        // A stale selection from before the host replaced the draft (e.g. after send).
        guard range.upperBound <= text.endIndex else { return nil }
        return NSRange(range, in: text)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MobileMentionTextView
        /// True while SwiftUI pushes state into the view; UIKit callbacks then must not write it back.
        var isApplyingUpdate = false

        init(parent: MobileMentionTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingUpdate else { return }
            let current = textView.text ?? ""
            if parent.text != current { parent.text = current }
            publishSelection(of: textView)
            if let chipView = textView as? MentionChipTextView {
                chipView.mentionRanges = parent.mentionRanges(in: current)
                chipView.applyStyling()
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isApplyingUpdate else { return }
            publishSelection(of: textView)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            guard !isApplyingUpdate, !parent.isFocused else { return }
            parent.isFocused = true
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            guard !isApplyingUpdate, parent.isFocused else { return }
            parent.isFocused = false
        }

        /// Backspace at the end of a chip removes the whole mention, like the desktop composer.
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text.isEmpty, range.length == 1, textView.markedTextRange == nil,
                  let chipView = textView as? MentionChipTextView,
                  let chip = chipView.mentionRanges.first(where: { NSMaxRange($0) == NSMaxRange(range) })
            else { return true }
            // Delete on the next turn so the whole-chip edit runs through the normal
            // delegate and undo pipeline instead of re-entering this callback.
            DispatchQueue.main.async { [weak textView] in
                guard let textView, NSMaxRange(chip) <= textView.textStorage.length else { return }
                textView.selectedRange = chip
                textView.deleteBackward()
            }
            return false
        }

        private func publishSelection(of textView: UITextView) {
            let current = textView.text ?? ""
            guard let range = Range(textView.selectedRange, in: current) else { return }
            parent.selection = range.isEmpty
                ? TextSelection(insertionPoint: range.lowerBound)
                : TextSelection(range: range)
        }
    }
}

/// `UITextView` that paints a rounded chip behind each mention range.
final class MentionChipTextView: UITextView {
    static var baseFont: UIFont { UIFont.preferredFont(forTextStyle: .body) }
    static var chipFont: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
    }
    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: baseFont, .foregroundColor: UIColor.label]
    }

    var mentionRanges: [NSRange] = [] {
        didSet { if oldValue != mentionRanges { setNeedsLayout() } }
    }
    var historyAction: MobileComposerHistoryAction?
    weak var photoAttachments: MobileAgentAttachmentDraft?
    private lazy var historyKeyCommands = [
        UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(recallPreviousMessage)),
        UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(recallNextMessage))
    ].map { command in
        command.wantsPriorityOverSystemBehavior = true
        return command
    }
    private var chipLayers: [CAShapeLayer] = []

    init() {
        super.init(frame: .zero, textContainer: nil)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self]) {
            (view: MentionChipTextView, _: UITraitCollection) in
            view.applyStyling()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var keyCommands: [UIKeyCommand]? {
        guard historyAction != nil else { return super.keyCommands }
        return historyKeyCommands + (super.keyCommands ?? [])
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(paste(_:)):
            if photoAttachments?.canAddAttachments == true, UIPasteboard.general.hasImages { return true }
            return super.canPerformAction(action, withSender: sender)
        case #selector(recallPreviousMessage):
            return markedTextRange == nil && historyAction?(true) != nil
        case #selector(recallNextMessage):
            return markedTextRange == nil && historyAction?(false) != nil
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    override func paste(_ sender: Any?) {
        let clipboard = UIPasteboard.general
        guard let photoAttachments, photoAttachments.canAddAttachments, clipboard.hasImages else {
            super.paste(sender)
            return
        }
        // Read clipboard items only in response to the user's Paste action.
        let providers = clipboard.itemProviders
        guard providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) else {
            super.paste(sender)
            return
        }
        Task { await photoAttachments.pastePhotos(from: providers) }
    }

    @objc private func recallPreviousMessage() {
        historyAction?(true)?()
    }

    @objc private func recallNextMessage() {
        historyAction?(false)?()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        applyStyling()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutChips()
    }

    /// Re-applies base and chip attributes without changing the text or selection.
    func applyStyling() {
        guard markedTextRange == nil else { return }
        let storage = textStorage
        let length = storage.length
        let selected = selectedRange
        storage.beginEditing()
        storage.setAttributes(Self.baseAttributes, range: NSRange(location: 0, length: length))
        for range in mentionRanges where NSMaxRange(range) <= length {
            storage.addAttributes([.font: Self.chipFont, .foregroundColor: tintColor as Any], range: range)
            let end = NSMaxRange(range)
            if end < length, (storage.string as NSString).character(at: end) == 32 {
                storage.addAttribute(.kern, value: 5, range: NSRange(location: end, length: 1))
            }
        }
        storage.endEditing()
        if selectedRange != selected, NSMaxRange(selected) <= length { selectedRange = selected }
        // Text typed right after a chip must not inherit its styling.
        typingAttributes = Self.baseAttributes
        setNeedsLayout()
    }

    private func layoutChips() {
        let ranges = mentionRanges.filter { NSMaxRange($0) <= textStorage.length }
        while chipLayers.count > ranges.count {
            chipLayers.removeLast().removeFromSuperlayer()
        }
        while chipLayers.count < ranges.count {
            let chip = CAShapeLayer()
            layer.insertSublayer(chip, at: 0)
            chipLayers.append(chip)
        }
        let fill = tintColor.withAlphaComponent(0.16).resolvedColor(with: traitCollection).cgColor
        for (chip, range) in zip(chipLayers, ranges) {
            let path = UIBezierPath()
            // Selection rects extend to the margin at soft wraps. Bound each line to the actual glyphs.
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, line, _ in
                let part = NSIntersectionRange(glyphs, line)
                let bounds = self.layoutManager.boundingRect(forGlyphRange: part, in: self.textContainer)
                let rect = CGRect(x: bounds.minX, y: used.minY, width: bounds.width, height: used.height)
                path.append(UIBezierPath(roundedRect: rect.insetBy(dx: -2, dy: 0), cornerRadius: 5))
            }
            chip.path = path.cgPath
            chip.fillColor = fill
        }
    }
}

// MARK: - Keyboard avoidance fallback

extension View {
    /// Lifts a bottom composer above the docked keyboard when SwiftUI's own
    /// keyboard avoidance leaves it (and its floating `@` suggestions) covered.
    /// A no-op whenever SwiftUI already placed the composer above the keyboard.
    func mobileKeyboardAvoidanceFallback(isActive: Bool) -> some View {
        modifier(MobileKeyboardLiftModifier(isActive: isActive))
    }
}

private struct MobileKeyboardLiftModifier: ViewModifier {
    let isActive: Bool
    @State private var lift: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.bottom, lift)
            // Measures the padded frame, whose bottom edge doesn't move as the lift changes.
            .background {
                MobileKeyboardOverlapReader(isActive: isActive, lift: $lift)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct MobileKeyboardOverlapReader: UIViewRepresentable {
    let isActive: Bool
    @Binding var lift: CGFloat

    func makeUIView(context: Context) -> KeyboardOverlapProbeView {
        let view = KeyboardOverlapProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: KeyboardOverlapProbeView, context: Context) {
        let binding = $lift
        uiView.onChange = { value in
            withAnimation(.snappy(duration: 0.25)) { binding.wrappedValue = value }
        }
        uiView.isActive = isActive
    }
}

final class KeyboardOverlapProbeView: UIView {
    var onChange: ((CGFloat) -> Void)?
    var isActive = false {
        didSet { if oldValue != isActive { recompute() } }
    }
    /// End frame of the keyboard in screen coordinates, or nil while hidden.
    private var keyboardFrame: CGRect?
    private var reported: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardDidSettle(_:)), name: UIResponder.keyboardDidShowNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardDidSettle(_:)), name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func keyboardDidSettle(_ notification: Notification) {
        keyboardFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        recompute()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        recompute()
    }

    @objc private func keyboardWillHide(_ notification: Notification) {
        keyboardFrame = nil
        report(0)
    }

    private func recompute() {
        guard isActive, let window, let screenFrame = keyboardFrame, !screenFrame.isEmpty else {
            report(0)
            return
        }
        let keyboard = window.convert(screenFrame, from: window.screen.coordinateSpace)
        let composer = convert(bounds, to: window)
        // Ignore floating/undocked keyboards and keyboards beside the composer.
        guard keyboard.maxY >= window.bounds.maxY - 1,
              keyboard.minX < composer.maxX, keyboard.maxX > composer.minX else {
            report(0)
            return
        }
        report(max(0, (composer.maxY - keyboard.minY).rounded(.up)))
    }

    private func report(_ value: CGFloat) {
        guard abs(value - reported) > 0.5 else { return }
        reported = value
        // Never write SwiftUI state from inside a view update.
        DispatchQueue.main.async { [weak self] in self?.onChange?(value) }
    }
}
