import RxCodeCore
import SwiftUI

/// Lists comments on selected plan text that will be sent with the next
/// debate message. Each comment can be edited or removed before sending.
struct CodingPlanQueuedCommentsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var room: CodingPlanRoom
    @State private var confirmingRemoveAll = false

    var body: some View {
        NavigationStack {
            Group {
                if room.queuedComments.isEmpty {
                    ContentUnavailableView(
                        "No Queued Comments", systemImage: "text.bubble",
                        description: Text("Select text in the plan and choose Comment to add one.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(room.queuedComments) { item in
                            NavigationLink(value: item.id) { row(item) }
                                .contextMenu {
                                    Button("Remove", systemImage: "trash", role: .destructive) { remove(item.id) }
                                }
                        }
                        .onDelete { offsets in
                            withAnimation(reduceMotion ? nil : .default) { room.queuedComments.remove(atOffsets: offsets) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("coding-plan-queued-comment-list")
                }
            }
            .navigationTitle("Queued Comments")
            .navigationSubtitle("Sent together with your next message.")
            .navigationDestination(for: UUID.self) { id in
                if let item = room.queuedComments.first(where: { $0.id == id }) {
                    CodingPlanQueuedCommentEditor(comment: item) { updated in
                        if let index = room.queuedComments.firstIndex(where: { $0.id == id }) {
                            room.queuedComments[index] = updated
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if !room.queuedComments.isEmpty {
                    ToolbarItem(placement: .destructiveAction) {
                        Button("Remove All", role: .destructive) { confirmingRemoveAll = true }
                            .accessibilityIdentifier("coding-plan-remove-queued-comments")
                    }
                }
            }
            .confirmationDialog("Remove all queued comments?", isPresented: $confirmingRemoveAll) {
                Button("Remove All", role: .destructive) {
                    withAnimation(reduceMotion ? nil : .default) { room.queuedComments.removeAll() }
                }
            } message: {
                Text("These comments haven’t been sent yet.")
            }
        }
        .frame(minWidth: 460, idealWidth: 520, minHeight: 360, idealHeight: 460, maxHeight: .infinity)
    }

    private func row(_ item: CodingPlanQueuedComment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(item.location).font(.caption.weight(.semibold)).monospacedDigit()
                if let version = item.versionNumber {
                    Text(verbatim: "v\(version)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("Remove", systemImage: "trash") { remove(item.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Remove this comment")
                    .accessibilityIdentifier("coding-plan-remove-queued-comment")
            }
            CodingPlanQuote(text: item.quote, lineLimit: 3)
            Text(item.comment).font(.body).lineLimit(4)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("coding-plan-queued-comment")
    }

    private func remove(_ id: UUID) {
        withAnimation(reduceMotion ? nil : .default) { room.queuedComments.removeAll { $0.id == id } }
    }
}

private struct CodingPlanQueuedCommentEditor: View {
    @Environment(\.dismiss) private var dismiss
    let comment: CodingPlanQueuedComment
    let save: (CodingPlanQueuedComment) -> Void
    @State private var text: String
    @FocusState private var focused: Bool

    init(comment: CodingPlanQueuedComment, save: @escaping (CodingPlanQueuedComment) -> Void) {
        self.comment = comment
        self.save = save
        _text = State(initialValue: comment.comment)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CodingPlanQuote(text: comment.quote, lineLimit: 6)
            TextEditor(text: $text)
                .focused($focused)
                .font(.body)
                .padding(6)
                .background(.background, in: .rect(cornerRadius: 6))
                .accessibilityLabel("Comment")
                .accessibilityIdentifier("coding-plan-queued-comment-text")
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(comment.location)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var updated = comment
                    updated.comment = trimmed
                    save(updated)
                    dismiss()
                }
                .disabled(trimmed.isEmpty || trimmed == comment.comment)
                .accessibilityIdentifier("coding-plan-save-queued-comment")
            }
        }
        .onAppear { focused = true }
    }
}

private struct CodingPlanQuote: View {
    let text: String
    let lineLimit: Int

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(lineLimit)
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                Capsule().fill(ClaudeTheme.accent.opacity(0.6)).frame(width: 3)
            }
    }
}
