import RxCodeChatKit
import RxCodeCore
import SwiftUI

private let planImagePreviewHeight: CGFloat = 420

struct TrackedPlanMarkdown: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let markdown: String
    let edits: [CodingPlanReview.Edit]
    var reviewer: String?
    var animateEdits = false
    var compact = false
    var addComment: ((Int, String) throws -> Void)?
    /// The whole plan and where `markdown` starts in it, when this view shows one passage.
    var source: (markdown: String, offset: Int)?
    /// Queues a comment on selected text: the quote, its source range, and the comment.
    var queueComment: ((String, NSRange?, String) -> Void)?

    private struct Selection: Identifiable {
        let id: Int
        let anchor: CGRect
    }
    private struct CommentDraft: Identifiable {
        let id = UUID()
        let selection: MarkdownTextSelection
    }
    @State private var selection: Selection?
    @State private var textSelection: MarkdownTextSelection?
    @State private var commentDraft: CommentDraft?
    @State private var outgoing: (markdown: String, ranges: [NSRange])?
    @State private var seen: [CodingPlanReview.Edit] = []

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let outgoing {
                PlanStrikethrough(markdown: outgoing.markdown, ranges: outgoing.ranges, compact: compact)
                    .id(outgoing.markdown)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            } else {
                document
                    .popover(item: $selection, attachmentAnchor: .rect(.rect(selection?.anchor ?? .zero))) { selected in
                        if edits.indices.contains(selected.id) {
                            PlanChangePopover(edit: edits[selected.id], reviewer: reviewer,
                                addComment: addComment.map { save in { try save(selected.id, $0) } })
                        }
                    }
                    .transition(.opacity)
            }
        }
        .overlay { selectionToolbar }
        .popover(item: $commentDraft, attachmentAnchor: .rect(.rect(commentDraft?.selection.bounds ?? .zero)),
                 arrowEdge: .bottom) { draft in
            PlanSelectionCommentPopover(
                quote: draft.selection.text,
                location: CodingPlanQueuedComment(
                    quote: "", lines: CodingPlanQueuedComment.lines(for: planRange(draft.selection.sourceRange), in: source?.markdown ?? markdown),
                    versionNumber: nil, comment: "").location,
                cancel: { commentDraft = nil }
            ) { comment in
                queueComment?(draft.selection.text, planRange(draft.selection.sourceRange), comment)
                commentDraft = nil
                textSelection = nil
                draft.selection.clear()
            }
        }
        .task(id: animateEdits && !reduceMotion ? edits : []) {
            guard animateEdits, !reduceMotion else { outgoing = nil; return }
            let arrivals = edits.filter { edit in
                !seen.contains { $0.original == edit.original && $0.replacement == edit.replacement }
            }
            seen = edits
            guard !arrivals.isEmpty, let previous = Self.beforeApplying(arrivals, to: markdown) else {
                outgoing = nil
                return
            }
            selection = nil
            textSelection = nil
            commentDraft = nil
            outgoing = previous
            do { try await Task.sleep(for: .milliseconds(previous.ranges.isEmpty ? 60 : 370)) }
            catch { return }
            withAnimation(.easeInOut(duration: 0.20)) { outgoing = nil }
        }
    }

    private func planRange(_ range: NSRange?) -> NSRange? {
        range.map { NSRange(location: $0.location + (source?.offset ?? 0), length: $0.length) }
    }

    private var document: MarkdownContentView {
        let view = MarkdownContentView(text: markdown, style: compact ? .rxCodeCompact : .rxCodeChat)
            .imagePreviews(maxHeight: planImagePreviewHeight)
            .annotating(edits.compactMap(\.range)) { index, anchor in
                selection = Selection(id: index, anchor: anchor)
            }
        guard queueComment != nil else { return view }
        return view.onTextSelection { textSelection = $0 }
    }

    /// Floats above the selected text, or below it when the selection is at the top.
    @ViewBuilder private var selectionToolbar: some View {
        if let textSelection, commentDraft == nil, outgoing == nil {
            GeometryReader { proxy in
                let bounds = textSelection.bounds
                let half: CGFloat = 70
                PlanSelectionToolbar(
                    comment: { commentDraft = CommentDraft(selection: textSelection) },
                    copy: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(textSelection.text, forType: .string)
                    }
                )
                .fixedSize()
                .position(x: min(max(bounds.midX, half), max(half, proxy.size.width - half)),
                          y: bounds.minY >= 40 ? bounds.minY - 22 : bounds.maxY + 22)
            }
            .transition(.opacity)
        }
    }

    /// Undo only the newly arrived edits for the duration of the strike animation.
    /// Earlier suggestions in the same streaming review stay in their revised form.
    private static func beforeApplying(_ edits: [CodingPlanReview.Edit], to markdown: String) -> (markdown: String, ranges: [NSRange])? {
        let current = markdown as NSString
        var previous = ""
        var ranges: [NSRange] = []
        var start = 0
        for edit in edits {
            guard let range = edit.range, range.location >= start, NSMaxRange(range) <= current.length,
                  current.substring(with: range) == edit.replacement else { return nil }
            previous += current.substring(with: NSRange(location: start, length: range.location - start))
            if !edit.original.isEmpty {
                ranges.append(NSRange(location: previous.utf16.count, length: edit.original.utf16.count))
                previous += edit.original
            }
            start = NSMaxRange(range)
        }
        previous += current.substring(from: start)
        return (previous, ranges)
    }
}

private struct PlanStrikethrough: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let markdown: String
    let ranges: [NSRange]
    var compact = true
    @State private var drawn = false

    var body: some View {
        StrokeText(markdown: markdown, ranges: ranges, compact: compact, progress: drawn || reduceMotion ? 1 : 0)
            .onAppear { withAnimation(reduceMotion ? nil : .linear(duration: 0.30)) { drawn = true } }
    }

    private struct StrokeText: View, Animatable {
        let markdown: String
        let ranges: [NSRange]
        let compact: Bool
        var progress: CGFloat
        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }
        var body: some View {
            MarkdownContentView(text: markdown, style: compact ? .rxCodeCompact : .rxCodeChat)
                .imagePreviews(maxHeight: planImagePreviewHeight)
                .crossingOut(ranges, progress: min(1, max(0, progress)))
        }
    }
}

private struct PlanChangePopover: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let edit: CodingPlanReview.Edit
    let reviewer: String?
    let addComment: ((String) throws -> Void)?
    @State private var commenting = false
    @State private var contentHeight: CGFloat = 160

    var body: some View {
        ScrollView {
            details.onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 308, height: min(contentHeight, 408))
        .padding(16)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coding-plan-change-details")
        .sheet(isPresented: $commenting) {
            if let addComment { PlanCommentSheet(save: addComment) }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Original text").font(.headline)
            if edit.original.isEmpty {
                Text("This passage was added.").foregroundStyle(.secondary)
            } else {
                // The header already marks this as replaced text; striking and dimming
                // the whole passage makes it unreadable on the translucent popover.
                MarkdownContentView(text: edit.original, style: .rxCodeCompact)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                    .accessibilityIdentifier("coding-plan-original-text")
            }
            Divider()
            Text("Comments").font(.headline)
            let comment = edit.comment.map { CodingPlanReview.feedbackMarkdown($0) } ?? ""
            if !comment.isEmpty {
                commentRow(author: reviewer ?? String(localized: "Reviewer"), markdown: comment)
            }
            let comments = edit.userComments ?? []
            ForEach(Array(comments.enumerated()), id: \.offset) { _, comment in
                commentRow(author: String(localized: "You"), markdown: comment)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if comment.isEmpty && comments.isEmpty {
                Text("No comments yet.").font(.callout).foregroundStyle(.secondary)
            }
            if addComment != nil {
                Button("Add Comment…", systemImage: "text.bubble") { commenting = true }
                    .accessibilityIdentifier("coding-plan-add-comment")
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: edit.userComments?.count)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func commentRow(author: String, markdown: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(author).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            MarkdownContentView(text: markdown, style: .rxCodeCompact)
        }
    }
}

private struct PlanCommentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let save: (String) throws -> Void
    @State private var text = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .focused($focused)
                .accessibilityLabel("Comment")
                .accessibilityIdentifier("coding-plan-comment-text")
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Add Comment")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save Comment") {
                            do { try save(text); dismiss() }
                            catch { self.error = error.localizedDescription }
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
        .frame(minWidth: 360, idealWidth: 440, minHeight: 240, idealHeight: 300, maxHeight: .infinity)
        .onAppear { focused = true }
        .planningError($error)
    }
}

private struct PlanSelectionToolbar: View {
    let comment: () -> Void
    let copy: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: comment) {
                Label("Comment", systemImage: "text.bubble")
            }
            .accessibilityIdentifier("coding-plan-selection-comment")
            .help("Comment on the selected text")
            Divider().frame(height: 14)
            Button(action: copy) {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("coding-plan-selection-copy")
            .help("Copy the selected text")
        }
        .buttonStyle(.borderless)
        .font(.callout.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coding-plan-selection-toolbar")
    }
}

private struct PlanSelectionCommentPopover: View {
    let quote: String
    let location: String
    let cancel: () -> Void
    let add: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Add Comment").font(.headline)
                Spacer(minLength: 8)
                Text(location).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(quote)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .padding(.leading, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    Capsule().fill(ClaudeTheme.accent.opacity(0.6)).frame(width: 3)
                }
                .accessibilityLabel("Selected text: \(quote)")
                .accessibilityIdentifier("coding-plan-selection-quote")
            TextEditor(text: $text)
                .focused($focused)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 96)
                .background(.background.opacity(0.6), in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("What should change here?")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Comment")
                .accessibilityIdentifier("coding-plan-selection-comment-text")
            HStack {
                Text("Sent with your next message.").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Add to Message") { add(trimmed) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(trimmed.isEmpty)
                    .accessibilityIdentifier("coding-plan-queue-comment")
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coding-plan-selection-comment-popover")
    }
}
