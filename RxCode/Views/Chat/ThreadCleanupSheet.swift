import AppKit
import RxCodeCore
import SwiftUI

struct ThreadCleanupSheet: View {
    typealias Item = ThreadTemporaryFiles.Item
    let items: [Item]
    let move: ([Item]) async -> [Item]

    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var sizes: [String: Int64] = [:]
    @State private var measured = Set<String>()
    @State private var confirming = false
    @State private var moving = false
    @State private var failed = [Item]()

    private var selection: [Item] { items.filter { selected.contains($0.id) } }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("Review each item before moving it to Trash. Folders may contain screenshots or files shared with other threads.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(20)
                Divider()
                List(items) { item in
                    row(item).padding(.vertical, 5)
                }
                .listStyle(.inset)
                Divider()
                HStack {
                    Text(selected.isEmpty ? "No items selected" : "\(selected.count) selected")
                    Spacer()
                    if !selected.isEmpty, selected.allSatisfy({ sizes[$0] != nil }) {
                        Text(bytes(selected.reduce(0) { $0 + (sizes[$1] ?? 0) }))
                            .monospacedDigit().bold()
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Temporary Files")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(moving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move to Trash…") { confirming = true }.disabled(selected.isEmpty || moving)
                }
            }
            .disabled(moving)
            .overlay {
                if moving {
                    ProgressView("Moving to Trash…")
                        .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .frame(width: 590, height: 420)
        .interactiveDismissDisabled(moving)
        .task {
            for item in items {
                guard !Task.isCancelled else { return }
                sizes[item.id] = await item.allocatedBytes()
                measured.insert(item.id)
            }
        }
        .alert("Move selected items to Trash?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { moveSelection() }
        } message: {
            Text("This includes all contents of selected folders. Empty Trash in Finder to reclaim disk space.")
        }
        .alert("Some items could not be moved", isPresented: Binding(get: { !failed.isEmpty }, set: { if !$0 { dismiss() } })) {
            Button("Done") { dismiss() }
        } message: {
            Text("These items changed, are in use, or are inaccessible.\n" + failed.map(\.url.lastPathComponent).joined(separator: "\n"))
        }
    }

    private func row(_ item: Item) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { value in
                if value { selected.insert(item.id) } else { selected.remove(item.id) }
            })) {
                Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                    .foregroundStyle(.blue).font(.title2)
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel(item.url.lastPathComponent)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(item.isManaged ? "Thread workspace" : "Referenced in /tmp")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(sizes[item.id].map(bytes) ?? (measured.contains(item.id) ? "Unknown" : "Calculating…"))
                .monospacedDigit().foregroundStyle(.secondary)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Reveal in Finder")
            .accessibilityLabel("Reveal in Finder")
        }
        .help(item.url.path)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func moveSelection() {
        let requested = selection
        moving = true
        Task {
            let moved = await move(requested)
            moving = false
            failed = requested.filter { !moved.contains($0) }
            if failed.isEmpty { dismiss() }
        }
    }
}
