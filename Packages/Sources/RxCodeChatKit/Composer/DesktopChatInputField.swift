#if os(macOS)
import RxCodeCore
import SwiftUI

/// The native editor and its attachment, IME and height behavior are shared by both chat hosts.
public struct DesktopChatInputField: View {
    private let text: Binding<String>
    private let editor: IMETextView
    private let attachments: [Attachment]
    private let onAdd: (Attachment, AttachmentInsertionSource) -> String?
    private let onRemove: (Attachment) -> Void
    @State private var measuredHeight: CGFloat = 20

    public init(text: Binding<String>, isFocused: Binding<Bool>, hasMarkedText: Binding<Bool>,
                focusTrigger: UUID?, placeholder: String, attachments: [Attachment] = [],
                onReturn: @escaping () -> Void,
                onUpArrow: @escaping () -> Bool = { false },
                onDownArrow: @escaping () -> Bool = { false },
                onTab: @escaping () -> Bool = { false },
                onEscape: @escaping () -> Bool = { false },
                onPasteCommandV: @escaping () -> Bool = { false },
                accessibilityIdentifier: String = "chat-input-text-view",
                onTextViewReady: @escaping (NSTextView) -> Void,
                onAdd: @escaping (Attachment, AttachmentInsertionSource) -> String?,
                onRemove: @escaping (Attachment) -> Void = { _ in }) {
        self.text = text
        self.attachments = attachments
        self.onAdd = onAdd
        self.onRemove = onRemove
        editor = IMETextView(
            text: text, isFocused: isFocused, hasMarkedText: hasMarkedText, focusTrigger: focusTrigger,
            font: .systemFont(ofSize: ClaudeTheme.size(14)), textColor: NSColor(ClaudeTheme.textPrimary),
            chipColor: NSColor(ClaudeTheme.accent), placeholder: placeholder, onReturn: onReturn,
            onUpArrow: onUpArrow, onDownArrow: onDownArrow, onTab: onTab, onEscape: onEscape,
            onPasteCommandV: onPasteCommandV, accessibilityIdentifier: accessibilityIdentifier,
            onTextViewReady: onTextViewReady
        )
    }

    public var body: some View {
        AttachmentTextField(editor: editor, attachments: attachments, editorHeight: min(max(measuredHeight, 38), 200),
                            showsFilePicker: false, onAdd: onAdd, onRemove: onRemove)
            .background(InputHeightMeasurer(text: text.wrappedValue, measuredHeight: $measuredHeight))
    }
}

// IMETextView's NSScrollView doesn't surface intrinsic height, so a hidden Text at the same
// width/font reports the wrapped height that drives editor height.
private struct InputHeightMeasurer: View {
    let text: String
    @Binding var measuredHeight: CGFloat

    var body: some View {
        GeometryReader { geo in
            Text(measuringText)
                .font(.system(size: ClaudeTheme.size(14)))
                .frame(width: geo.size.width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(heightReporter)
                .hidden()
                .allowsHitTesting(false)
        }
    }

    private var heightReporter: some View {
        GeometryReader { inner in
            Color.clear
                .onAppear { measuredHeight = inner.size.height }
                .onChange(of: inner.size.height) { _, h in
                    measuredHeight = h
                }
        }
    }

    // A trailing \n has zero intrinsic height when rendered through Text, so append a space to
    // force the empty final line to be measured. Cap input length: the editor height saturates
    // at 10 lines (~200pt), so once the text definitely exceeds that we don't need exact height
    // and can avoid laying out arbitrarily large pasted buffers on every keystroke.
    private var measuringText: String {
        if text.isEmpty { return " " }
        let capped = text.count > 2000 ? String(text.prefix(2000)) : text
        return capped.hasSuffix("\n") ? capped + " " : capped
    }
}
#endif
