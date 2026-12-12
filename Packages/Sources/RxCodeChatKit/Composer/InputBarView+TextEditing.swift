#if os(macOS)
import SwiftUI
import TipKit
import UniformTypeIdentifiers
import RxCodeCore

extension InputBarView {
    @ViewBuilder
    var inputTextField: some View {
        DesktopChatInputField(
            text: Bindable(windowState).inputText, isFocused: $isInputFocused,
            hasMarkedText: $inputHasMarkedText, focusTrigger: inputFocusTrigger,
            placeholder: composerPlaceholder, attachments: windowState.attachments.filter { !$0.isSelection },
            onReturn: handleReturnKey,
            onUpArrow: { handleUpArrow() == .handled },
            onDownArrow: { handleDownArrow() == .handled },
            onTab: { handleTab() == .handled },
            onEscape: handleEscapeKey,
            onPasteCommandV: handlePaste,
            onTextViewReady: { [inputEditor, serverNames] in inputEditor.attach(to: $0, serverNames: serverNames) },
            onAdd: { attachment, source in
                if source == .paste {
                    let enabled = attachment.type == .image ? chatBridge.autoPreviewSettings.image : chatBridge.autoPreviewSettings.filePath
                    if !enabled {
                        if !attachment.path.isEmpty { insertAtCursor(attachment.path) }
                        return nil
                    }
                }
                addComposerAttachment(attachment)
                return nil
            }, onRemove: { windowState.removeAttachment($0.id) })
        .id(textFieldLayoutID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-input")
        .onChange(of: serverNames) { _, names in
            inputEditor.mentionChips?.mentions = MCPServerMentions(names: names)
        }
        .onChange(of: windowState.inputText) { oldValue, newValue in
            inputEditor.mentionChips?.needsDisplay = true
            handleInputTextChange(oldValue: oldValue, newValue: newValue)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { notification in
            guard showAtPopup, let editor = notification.object as? NSTextView, editor === inputEditor.textView,
                  editor.string == windowState.inputText else { return }
            updateAtPopup(for: currentAtMention(in: windowState.inputText))
        }
    }

    private func handleInputTextChange(oldValue: String, newValue: String) {
        let selections = windowState.selectedProjectMentions
        if !selections.isEmpty {
            let reconciled = ProjectMentionMatcher.reconcileSelections(selections, in: newValue)
            if selections != reconciled { windowState.selectedProjectMentions = reconciled }
        }
        if let completedMentionDraft {
            self.completedMentionDraft = nil
            if completedMentionDraft == newValue {
                activeAtMention = nil
                return
            }
        }

        // Safety net for paste routes onKeyPress doesn't intercept (context menu, Edit menu).
        // delta > 1 filters out single-keystroke typing; IME commits are too short to hit
        // the longTextThreshold, so false positives are not a concern.
        let isHistoryRecall = recalledHistoryText == newValue
        recalledHistoryText = nil
        if !isHistoryRecall, newValue.count - oldValue.count > 1,
           let inserted = insertedSubstring(oldValue: oldValue, newValue: newValue) {
            if let attachment = attachmentFromPastedText(inserted) {
                windowState.addAttachment(attachment)
                windowState.inputText = oldValue
                return
            }
            if chatBridge.autoPreviewSettings.longText,
               inserted.count >= AttachmentFactory.longTextThreshold {
                windowState.addAttachment(AttachmentFactory.fromLongText(inserted))
                windowState.inputText = oldValue
                return
            }
        }

        let trimmed = newValue.trimmingCharacters(in: .whitespaces)
        let hasSpaceAfterSlash = newValue.contains(" ")
        let shouldShowSlash = trimmed.hasPrefix("/") && !hasSpaceAfterSlash
        if shouldShowSlash != showSlashPopup {
            withAnimation(.easeOut(duration: 0.15)) { showSlashPopup = shouldShowSlash }
        }
        if shouldShowSlash { slashSelectedIndex = 0 }

        updateAtPopup(for: shouldShowSlash ? nil : currentAtMention(in: newValue))
    }

    private func updateAtPopup(for mention: ActiveAtMention?) {
        if activeAtMention != mention { atSelectedID = nil }
        activeAtMention = mention
        let shouldShow = mention != nil
        if shouldShow != showAtPopup {
            if shouldShow { atCategory = .all }
            withAnimation(.easeOut(duration: 0.15)) { showAtPopup = shouldShow }
        }
    }

    private func handleUpArrow() -> KeyPress.Result {
        guard !inputHasMarkedText else { return .ignored }
        if moveAtSelection(by: -1) { return .handled }
        if showSlashPopup && !slashFilteredCommands.isEmpty {
            let count = slashFilteredCommands.count
            slashSelectedIndex = (slashSelectedIndex - 1 + count) % count
            return .handled
        }
        let draft = isAgentConversation ? windowState.inputText : ""
        return applyHistoryText(messageHistory.previous(in: userMessageHistory, currentText: draft))
    }

    private func handleDownArrow() -> KeyPress.Result {
        guard !inputHasMarkedText else { return .ignored }
        if moveAtSelection(by: 1) { return .handled }
        if showSlashPopup && !slashFilteredCommands.isEmpty {
            let count = slashFilteredCommands.count
            slashSelectedIndex = (slashSelectedIndex + 1) % count
            return .handled
        }
        return applyHistoryText(messageHistory.next(in: userMessageHistory))
    }

    private func applyHistoryText(_ text: String?) -> KeyPress.Result {
        guard let text else { return .ignored }
        if text != windowState.inputText {
            recalledHistoryText = text
            windowState.inputText = text
        }
        return .handled
    }

    private func handleTab() -> KeyPress.Result {
        if selectCurrentAtSuggestion() { return .handled }
        guard showSlashPopup && !slashFilteredCommands.isEmpty else { return .ignored }
        let commands = slashFilteredCommands
        if slashSelectedIndex < commands.count { selectSlashCommand(commands[slashSelectedIndex]) }
        return .handled
    }

    // Returns true to suppress NSTextView's native paste; false lets the default plain-text paste run.
    private func handlePaste() -> Bool {
        let pb = NSPasteboard.general

        guard let text = pb.string(forType: .string), !text.isEmpty else { return true }

        if let attachment = attachmentFromPastedText(text) {
            addComposerAttachment(attachment)
            return true
        }

        if chatBridge.autoPreviewSettings.longText,
           text.count >= AttachmentFactory.longTextThreshold {
            windowState.addAttachment(AttachmentFactory.fromLongText(text))
            return true
        }

        insertAtCursor(text)
        return true
    }

    private func attachmentFromPastedText(_ text: String) -> Attachment? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let attachment = attachmentFromPathText(trimmed) {
            let allowed = attachment.type == .image
                ? chatBridge.autoPreviewSettings.image
                : chatBridge.autoPreviewSettings.filePath
            if allowed { return attachment }
        }
        if chatBridge.autoPreviewSettings.url,
           !trimmed.contains(" "), !trimmed.contains("\n"),
           let url = URL(string: trimmed),
           let scheme = url.scheme, ["http", "https"].contains(scheme),
           url.host != nil {
            return AttachmentFactory.fromURL(url)
        }
        return nil
    }

    /// Assumes a single insertion (paste/type at one cursor position) — not a general diff.
    private func insertedSubstring(oldValue: String, newValue: String) -> String? {
        guard newValue.count > oldValue.count else { return nil }

        var oldPrefix = oldValue.startIndex
        var newPrefix = newValue.startIndex
        while oldPrefix < oldValue.endIndex, newPrefix < newValue.endIndex,
              oldValue[oldPrefix] == newValue[newPrefix] {
            oldValue.formIndex(after: &oldPrefix)
            newValue.formIndex(after: &newPrefix)
        }

        var oldSuffix = oldValue.endIndex
        var newSuffix = newValue.endIndex
        while oldSuffix > oldPrefix, newSuffix > newPrefix {
            let prevOld = oldValue.index(before: oldSuffix)
            let prevNew = newValue.index(before: newSuffix)
            guard oldValue[prevOld] == newValue[prevNew] else { break }
            oldSuffix = prevOld
            newSuffix = prevNew
        }

        guard newPrefix < newSuffix else { return nil }
        return String(newValue[newPrefix..<newSuffix])
    }

    // Image paths skip fileExists — some screenshot tools write the clipboard before the file.
    private func attachmentFromPathText(_ trimmed: String) -> Attachment? {
        guard !trimmed.contains("\n"), !trimmed.isEmpty else { return nil }

        let path: String
        if trimmed.hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { return nil }
            path = url.path
        } else if trimmed.hasPrefix("/") {
            path = trimmed
        } else if trimmed.hasPrefix("~/") {
            path = (trimmed as NSString).expandingTildeInPath
        } else {
            return nil
        }

        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        if AttachmentFactory.imageExtensions.contains(ext) {
            return AttachmentFactory.fromFileURL(url)
        }
        if FileManager.default.fileExists(atPath: path) {
            return AttachmentFactory.fromFileURL(url)
        }
        return nil
    }

    func addComposerAttachment(_ attachment: Attachment) {
        guard let editor = inputEditor.textView else {
            windowState.addAttachment(attachment)
            return
        }
        windowState.attachments.append(attachment)
        guard attachment.type == .image, var token = windowState.imageDisplayToken(for: attachment.id) else { return }
        let text = editor.string
        let selection = Range(editor.selectedRange(), in: text) ?? text.endIndex..<text.endIndex
        if let previous = text[..<selection.lowerBound].last, !previous.isWhitespace { token = " " + token }
        if text[selection.upperBound...].first?.isWhitespace != true { token += " " }
        insertAtCursor(token)
    }

    private func insertAtCursor(_ text: String) {
        if let editor = inputEditor.textView {
            editor.insertText(text, replacementRange: editor.selectedRange())
        } else {
            windowState.inputText += text
        }
    }

    // Recreate the text field to clear NSTextView state (e.g. after sending) and reassert focus.
    func resetIMEState() {
        textFieldLayoutID += 1
        DispatchQueue.main.async { inputFocusTrigger = UUID() }
    }

    private func handleEscapeKey() -> Bool {
        if showAtPopup {
            withAnimation(.easeOut(duration: 0.15)) { showAtPopup = false }
            return true
        }
        if showSlashPopup {
            withAnimation(.easeOut(duration: 0.15)) { showSlashPopup = false }
            return true
        }
        if !isAgentConversation, chatBridge.isStreaming {
            Task { await chatBridge.cancelStreaming() }
            return true
        }
        return false
    }
}

#endif
