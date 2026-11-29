import SwiftUI
import UIKit

/// Presents the system keyboard and forwards input to the focused application on the Mac.
struct MobileRemoteKeyboard: UIViewRepresentable {
    let onText: (String) -> Void
    let onDelete: () -> Void
    let onDismiss: () -> Void

    func makeUIView(context: Context) -> Receiver { Receiver() }

    func updateUIView(_ view: Receiver, context: Context) {
        view.onText = onText
        view.onDelete = onDelete
        view.onDismiss = onDismiss
    }

    static func dismantleUIView(_ view: Receiver, coordinator: ()) {
        view.onDismiss = nil
        _ = view.resignFirstResponder()
    }

    final class Receiver: UIView, UIKeyInput {
        var onText: ((String) -> Void)?
        var onDelete: (() -> Void)?
        var onDismiss: (() -> Void)?

        var autocapitalizationType: UITextAutocapitalizationType = .none
        var autocorrectionType: UITextAutocorrectionType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no

        override var canBecomeFirstResponder: Bool { true }
        // Backspace must work even when the text on the Mac predates this keyboard.
        var hasText: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { becomeFirstResponder() }
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { onDismiss?() }
            return resigned
        }

        func insertText(_ text: String) { onText?(text) }
        func deleteBackward() { onDelete?() }
    }
}
