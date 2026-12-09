import SwiftUI
import RxCodeChatKit
import RxCodeCore

struct DesignCommentPopover: View {
    let node: DesignMock.Node
    let notes: [DesignComment]
    let save: (String) throws -> Void
    @State private var draft = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(node.label).font(.headline)
            if !notes.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(notes) { note in
                            VStack(alignment: .leading, spacing: 3) {
                                MarkdownContentView(text: note.text)
                                if note.status == .sent { Text("Sent").font(.caption).foregroundStyle(.secondary) }
                                if note.status == .resolved { Text("Resolved").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 160)
            }
            TextField("Add a comment", text: $draft, axis: .vertical)
                .lineLimit(2...6).textFieldStyle(.roundedBorder).accessibilityIdentifier("design-comment-text")
            HStack {
                Spacer()
                Button("Add to Chat") {
                    do { try save(draft) } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("design-save-comment")
            }
        }.padding(14).frame(width: 300).planningError($error)
    }
}

struct DesignIssuesPopover: View {
    let comments: [DesignComment]
    let issues: [DesignIssue]
    let canSend: Bool
    let send: (Set<UUID>, [DesignIssue]) -> Void
    @State private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Issues").font(.headline)
            if comments.isEmpty && issues.isEmpty {
                ContentUnavailableView("No open issues", systemImage: "checkmark.bubble").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(comments) { c in
                            Toggle(isOn: includes(c.id.uuidString)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(commentHeader(for: c)).font(.caption.bold())
                                    if let origin = c.webOriginSummary {
                                        Text(origin).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    MarkdownContentView(text: c.text)
                                }
                            }
                        }
                        ForEach(issues) { issue in
                            Toggle(issue.message, isOn: includes(issue.id))
                        }
                    }.toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("Send to Agent") {
                        send(Set(comments.filter { selected.contains($0.id.uuidString) }.map(\.id)), issues.filter { selected.contains($0.id) })
                    }.disabled(!canSend || selected.isEmpty)
                        .help(canSend ? "Refine the affected design" : "Wait for the current turn to finish")
                }
            }
        }.padding(14).frame(width: 340, height: 300)
        .onAppear { selected = Set(comments.map { $0.id.uuidString } + issues.map(\.id)) }
    }

    private func commentHeader(for comment: DesignComment) -> String {
        if comment.status == .orphaned {
            return String(localized: "\(comment.nodeLabel) · Target no longer present")
        }
        return comment.nodeLabel
    }

    private func includes(_ id: String) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { if $0 { selected.insert(id) } else { selected.remove(id) } })
    }
}

struct DesignElementPicker: View {
    @Environment(\.dismiss) private var dismiss
    let version: DesignVersion
    let select: (DesignMock.Screen, DesignMock.Node) -> Void
    var body: some View {
        NavigationStack {
            List {
                ForEach(version.mock?.screens ?? []) { screen in
                    Section(screen.name) {
                        OutlineGroup([screen.root], children: \.outlineChildren) { node in
                            Button(node.label) { select(screen, node) }.buttonStyle(.plain)
                        }
                    }
                }
            }.navigationTitle("Choose an element")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }.frame(minWidth: 420, minHeight: 440, maxHeight: .infinity)
    }
}
