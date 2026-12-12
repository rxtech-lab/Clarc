import AppKit
import RxCodeCore
import SwiftUI

struct TemporaryFilesSheet: View {
    typealias Thread = SettingsThreadCleanup.Thread
    let catalog: () async -> SettingsThreadCleanup

    @Environment(\.dismiss) private var dismiss
    @State private var threads = [Thread]()
    @State private var scanID = UUID()
    @State private var scanning = true
    @State private var progress = 0.0
    @State private var sizes = [String: Int64]()
    @State private var measuring = false
    @State private var selection = [Thread]()
    @State private var moving = false
    @State private var skipped = 0

    private var itemIDs: Set<String> { Set(threads.flatMap { $0.items.map(\.id) }) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("Clear temporary files from one thread or all workspaces. Active threads are skipped. Chats and attachments stay in RxCode.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(20)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                HStack {
                    Button("Refresh", systemImage: "arrow.clockwise") { scanID = UUID() }
                        .labelStyle(.iconOnly)
                        .help("Scan again")
                    if !threads.isEmpty {
                        Text(threads.count == 1 ? "1 thread · \(formattedSize(itemIDs))" : "\(threads.count) threads · \(formattedSize(itemIDs))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Spacer()
                    Button("Clear All…", role: .destructive) { selection = threads }
                        .disabled(threads.isEmpty)
                }
                .disabled(scanning)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .navigationTitle("Temporary Files")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(moving)
                }
            }
            .disabled(moving)
            .overlay {
                if moving {
                    ProgressView("Moving to Trash…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .frame(width: 640, height: 460)
        .interactiveDismissDisabled(moving)
        .task(id: scanID) { await scan() }
        .alert("Move temporary files to Trash?", isPresented: Binding(
            get: { !selection.isEmpty }, set: { if !$0 { selection = [] } }
        ), presenting: selection) { requested in
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { clear(requested) }
        } message: { requested in
            let target = requested.count == 1 ? "“\(requested[0].title)”" : "all \(requested.count) listed threads"
            Text("This moves the listed files and entire folders for \(target) to Trash. Other threads may use these files. Empty Trash in Finder to reclaim disk space.")
        }
        .alert("Some items couldn’t be moved", isPresented: Binding(
            get: { skipped > 0 }, set: { if !$0 { skipped = 0 } }
        )) {
            Button("Refresh") { scanID = UUID() }
        } message: {
            Text("Items skipped: \(skipped). They may have changed, be in use, or be inaccessible.")
        }
    }

    @ViewBuilder private var content: some View {
        if scanning {
            ProgressView("Checking threads…", value: progress)
                .frame(width: 240)
        } else if threads.isEmpty {
            ContentUnavailableView("No Temporary Files", systemImage: "folder",
                                   description: Text("No files were found for inactive threads."))
        } else {
            List(threads) { thread in
                DisclosureGroup {
                    ForEach(thread.items) { item in
                        HStack {
                            Label(item.isManaged ? item.url.lastPathComponent : "/tmp/" + item.url.lastPathComponent,
                                  systemImage: item.isDirectory ? "folder" : "doc")
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Reveal in Finder", systemImage: "magnifyingglass") {
                                NSWorkspace.shared.activateFileViewerSelecting([item.url])
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Reveal in Finder")
                        }
                        .foregroundStyle(.secondary)
                        .help(item.url.path)
                    }
                } label: {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: thread.title).fontWeight(.medium).lineLimit(1)
                            Text(verbatim: thread.location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text(formattedSize(Set(thread.items.map(\.id))))
                            .foregroundStyle(.secondary).monospacedDigit()
                        Button("Clear…", role: .destructive) { selection = [thread] }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Clear temporary files for \(thread.title)")
                    }
                    .padding(.vertical, 5)
                }
            }
            .listStyle(.inset)
        }
    }

    private func formattedSize(_ ids: Set<String>) -> String {
        guard ids.allSatisfy({ sizes[$0] != nil }) else { return measuring ? "Calculating…" : "Size unknown" }
        return ByteCountFormatter.string(fromByteCount: ids.reduce(0) { $0 + (sizes[$1] ?? 0) }, countStyle: .file)
    }

    private func scan() async {
        scanning = true
        progress = 0
        threads = []
        sizes = [:]
        let found = await catalog().scan { done, total in progress = Double(done) / Double(total) }
        guard !Task.isCancelled else { return }
        threads = found
        scanning = false
        measuring = true
        for item in found.flatMap(\.items) where sizes[item.id] == nil {
            guard !Task.isCancelled else { return }
            let bytes = await item.allocatedBytes()
            guard !Task.isCancelled else { return }
            sizes[item.id] = bytes
        }
        measuring = false
    }

    private func clear(_ requested: [Thread]) {
        moving = true
        Task {
            let moved = await catalog().trash(requested)
            // A shared /tmp reference can appear under more than one thread.
            for index in threads.indices {
                threads[index].items.removeAll { moved.contains($0.id) }
            }
            threads.removeAll { $0.items.isEmpty }
            moving = false
            skipped = Set(requested.flatMap { $0.items.map(\.id) }).subtracting(moved).count
        }
    }
}
