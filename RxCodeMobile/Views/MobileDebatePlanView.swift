import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import UIKit

/// The plan shown beside the debate on desktop. Each passage renders on its own
/// so touching and holding it offers Comment, matching the desktop's
/// select-and-comment flow.
struct MobileDebatePlanView: View {
    enum Page: Equatable {
        case waiting
        case live(String, [PlanExplanation])
        case version(DebatePlanVersion, number: Int, [PlanExplanation])

        static func resolve(selectedID: UUID?, snapshot: DebateSnapshot?, versions: [DebatePlanVersion],
                            messages: [DebateMessage]) -> Page {
            if selectedID == nil, let snapshot, snapshot.liveWritesPlan == true {
                let explanations = snapshot.liveTools?.compactMap(PlanExplanation.init) ?? []
                let text = snapshot.liveText ?? ""
                if !text.isEmpty || !explanations.isEmpty { return .live(text, explanations) }
            }
            let id = selectedID ?? snapshot?.approvedVersionID ?? versions.last?.id
            guard let index = versions.firstIndex(where: { $0.id == id }) ?? versions.indices.last else { return .waiting }
            let version = versions[index]
            let author = messages.first { $0.versionID == version.id }
            return .version(version, number: index + 1, author?.tools?.compactMap(PlanExplanation.init) ?? [])
        }
    }

    let sessionID: String
    let page: Page
    let canComment: Bool
    let comment: (PlanMarkdownBlock, String, Int?) -> Void

    var body: some View {
        switch page {
        case .waiting:
            ContentUnavailableView("Awaiting the Draft", systemImage: "doc.text",
                                   description: Text("The planner’s response will appear here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .live(markdown, explanations):
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header(String(localized: "Live plan"), detail: String(localized: "Being written on your Mac"))
                    ForEach(explanations) { PlanExplanationCard($0) }
                    if !markdown.isEmpty { MobilePlanMarkdown(sessionID: sessionID, text: markdown, streaming: true) }
                }
                .padding()
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .mobileDismissesKeyboardOnScroll(.interactively)
            .accessibilityIdentifier("debate-plan")
        case let .version(version, number, explanations):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    header("v\(number) · \(version.title)",
                           detail: canComment ? String(localized: "Touch and hold a passage to comment on it.") : nil)
                    ForEach(explanations) { PlanExplanationCard($0) }
                    ForEach(PlanMarkdownBlock.split(version.markdown)) { block in
                        if let visual = PlanVisualBlock.find(in: block.markdown).first, visual.range.location == 0 {
                            visualCard(visual, in: version)
                        } else {
                            passage(block, in: version.markdown, number: number)
                        }
                    }
                    if let storyboard = version.storyboard, PlanVisualBlock.first(.storyboard, in: version.markdown) == nil {
                        MobilePlanMarkdown(sessionID: sessionID, text: storyboard)
                    }
                }
                .padding()
            }
            .id(version.id)
            .mobileDismissesKeyboardOnScroll(.interactively)
            .accessibilityIdentifier("debate-plan")
        }
    }

    private func header(_ title: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 4)
    }

    /// The studios run on the Mac. The phone shows the finished scenes, or what the agent plans to draw.
    private func visualCard(_ block: PlanVisualBlock, in version: DebatePlanVersion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch block.kind {
            case .storyboard:
                Label("Storyboard", systemImage: "rectangle.split.2x2").font(.headline)
                MobilePlanMarkdown(sessionID: sessionID, text: version.storyboard ?? block.content)
            case .designStudio:
                Label("Design Studio", systemImage: "rectangle.3.group").font(.headline)
                MobilePlanMarkdown(sessionID: sessionID, text: block.content)
                Text("Open this plan on your Mac to see the mock UI.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("debate-plan-\(block.kind.rawValue)")
    }

    private func passage(_ block: PlanMarkdownBlock, in markdown: String, number: Int) -> some View {
        MobilePlanMarkdown(sessionID: sessionID, text: block.markdown)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .contextMenu {
                if canComment {
                    Button("Comment…", systemImage: "text.bubble") {
                        MobileHaptics.buttonTap()
                        comment(block, markdown, number)
                    }
                }
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = block.markdown
                }
            }
            .accessibilityIdentifier("debate-plan-passage")
            .accessibilityAction(named: "Comment") {
                if canComment { comment(block, markdown, number) }
            }
    }
}

private struct MobilePlanMarkdown: View {
    @EnvironmentObject private var state: MobileAppState
    let sessionID: String
    let text: String
    var streaming = false
    @State private var localURLs: [URL: URL] = [:]
    @State private var loadError: String?
    @State private var attempt = 0

    private struct LoadID: Equatable {
        let images: Set<PlanImageReference>
        let attempt: Int
    }

    private var images: Set<PlanImageReference> {
        guard let id = UUID(uuidString: sessionID) else { return [] }
        return PlanImageReference.images(in: text, planID: id)
    }

    var body: some View {
        let references = images
        let markdown = localURLs.reduce(text) { text, pair in
            text.replacingOccurrences(of: pair.key.absoluteString, with: pair.value.absoluteString)
        }
        MarkdownContentView(text: markdown, showsTrailingCursor: streaming)
            .task(id: LoadID(images: references, attempt: attempt)) {
                await load(references)
            }
            .overlay(alignment: .bottomTrailing) {
                if let loadError {
                    Button("Retry image", systemImage: "arrow.clockwise") {
                        MobileHaptics.buttonTap()
                        attempt += 1
                    }
                    .accessibilityHint(loadError)
                }
            }
    }

    private func load(_ references: Set<PlanImageReference>) async {
        loadError = nil
        guard !references.isEmpty else { return }
        do {
            let directory = URL.cachesDirectory.appending(path: "PlanImages/\(sessionID)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for reference in references {
                let local = directory.appending(path: "\(reference.id.uuidString).jpg")
                if !FileManager.default.fileExists(atPath: local.path) {
                    let request = DebateRequest.image(sessionID: sessionID, imageID: reference.id)
                    let data = try await state.autopilotSend(.debates, .debate, body: request, as: Data.self)
                    try Task.checkCancellation()
                    try data.write(to: local, options: .atomic)
                }
                localURLs[reference.url] = local
            }
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }
}

/// A passage chosen for a comment, with the full plan for line numbers.
struct MobilePlanCommentTarget: Identifiable {
    let block: PlanMarkdownBlock
    let markdown: String
    let versionNumber: Int?
    var id: Int { block.id }
}

/// Composes one comment. Selecting part of the passage narrows the quote, the
/// same as selecting text before commenting on the desktop.
struct MobilePlanCommentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: MobilePlanCommentTarget
    let add: (PlanSelectionComment) -> Void
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var text = ""
    @FocusState private var focused: Bool

    private var quoteRange: NSRange {
        guard selection.length > 0 else { return target.block.range }
        return NSRange(location: target.block.range.location + selection.location, length: selection.length)
    }

    private var lines: ClosedRange<Int>? { PlanSelectionComment.lines(for: quoteRange, in: target.markdown) }
    private var location: String { PlanSelectionComment.location(of: lines) }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SelectablePassage(text: target.block.markdown, selection: $selection)
                        .accessibilityIdentifier("debate-comment-passage")
                } header: {
                    HStack {
                        Text("Passage")
                        Spacer()
                        Text(location).monospacedDigit()
                    }
                } footer: {
                    Text(selection.length > 0 ? "Only the selected text is quoted."
                                              : "Select part of the passage to quote only that text.")
                }
                Section("Comment") {
                    TextField("What should change here?", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($focused)
                        .accessibilityIdentifier("debate-comment-text")
                }
            }
            .navigationTitle("Add Comment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        MobileHaptics.buttonTap()
                        let quote = (target.markdown as NSString).substring(with: quoteRange)
                        add(PlanSelectionComment(quote: quote, lines: lines, versionNumber: target.versionNumber, comment: trimmed))
                        dismiss()
                    }
                    .disabled(trimmed.isEmpty)
                    .accessibilityIdentifier("debate-add-comment")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
    }
}

/// Read-only, selectable passage text. SwiftUI text selection cannot report
/// the selected range, so the sheet uses a non-editable text view.
private struct SelectablePassage: UIViewRepresentable {
    let text: String
    @Binding var selection: NSRange

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        let size = UIFont.preferredFont(forTextStyle: .callout).pointSize
        view.font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: .monospacedSystemFont(ofSize: size, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.selection = $selection
        if view.text != text { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 320
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: ceil(height))
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var selection: Binding<NSRange>

        init(selection: Binding<NSRange>) { self.selection = selection }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let range = textView.selectedRange
            if selection.wrappedValue != range { selection.wrappedValue = range }
        }
    }
}

/// Lists the comments that will be sent with the next debate message.
struct MobileDebateCommentsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var comments: [PlanSelectionComment]
    @State private var confirmingRemoveAll = false

    var body: some View {
        NavigationStack {
            Group {
                if comments.isEmpty {
                    ContentUnavailableView("No Comments", systemImage: "text.bubble",
                                           description: Text("Touch and hold a passage in the plan to comment on it."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(comments) { comment in
                                row(comment)
                            }
                            .onDelete { offsets in
                                MobileHaptics.buttonTap()
                                comments.remove(atOffsets: offsets)
                            }
                        } footer: {
                            Text("Sent with your next message.")
                        }
                    }
                }
            }
            .navigationTitle("Queued Comments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if !comments.isEmpty {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Remove All", role: .destructive) { confirmingRemoveAll = true }
                    }
                }
            }
            .confirmationDialog("Remove all queued comments?", isPresented: $confirmingRemoveAll, titleVisibility: .visible) {
                Button("Remove All", role: .destructive) {
                    MobileHaptics.buttonTap()
                    comments.removeAll()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ comment: PlanSelectionComment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(location(comment)).font(.caption.weight(.semibold)).foregroundStyle(.secondary).monospacedDigit()
            Text(comment.quote)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    Capsule().fill(ClaudeTheme.accent.opacity(0.6)).frame(width: 3)
                }
            Text(comment.comment)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("debate-queued-comment")
    }

    private func location(_ comment: PlanSelectionComment) -> String {
        let text = PlanSelectionComment.location(of: comment.lines)
        return comment.versionNumber.map { "\(text) · v\($0)" } ?? text
    }
}

extension PlanSelectionComment {
    /// "Line 4", "Lines 4–6", or "Selection" when the source line is unknown.
    static func location(of lines: ClosedRange<Int>?) -> String {
        guard let lines else { return String(localized: "Selection") }
        return lines.count == 1
            ? String(localized: "Line \(lines.lowerBound)")
            : String(localized: "Lines \(lines.lowerBound)–\(lines.upperBound)")
    }
}
