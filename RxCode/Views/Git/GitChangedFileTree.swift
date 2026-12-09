import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

/// Keep the tree and its lookup together so a status refresh replaces them atomically.
nonisolated struct GitChangedFiles<File: Equatable & Sendable>: Equatable, Sendable {
    let id = UUID()
    let files: [File]
    let tree: GitPathTree
    let expandedRows: [GitPathTree.Row]
    let byPath: [String: File]
    let fileTags: Set<String>
    let tags: Set<String>
    let prefix: String

    init(_ files: [File], path: KeyPath<File, String>, prefix: String = "") {
        self.files = files
        self.prefix = prefix
        byPath = Dictionary(files.map { ($0[keyPath: path], $0) }, uniquingKeysWith: { _, last in last })
        tree = GitPathTree(paths: Array(byPath.keys))
        expandedRows = tree.visibleRows(collapsing: [])
        fileTags = Set(byPath.keys.map { prefix + $0 })
        tags = fileTags.union(tree.folders.map { prefix + $0 })
    }

    func selectedFiles(in selection: Set<String>) -> [File] {
        guard !selection.isEmpty else { return [] }
        if selection == fileTags { return files }
        let paths = selection.compactMap { tag in
            tag.hasPrefix(prefix) ? String(tag.dropFirst(prefix.count)) : nil
        }
        if !paths.contains(where: tree.folders.contains) {
            return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { byPath[$0] }
        }
        return tree.filePaths(in: Set(paths)).compactMap { byPath[$0] }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.files == rhs.files }
}

extension GitChangedFiles where File == GitCommitFile {
    @concurrent static func load(in commit: GitCommit, at root: String, prefix: String = "") async -> Self {
        Self(await GitRepositoryLoader.files(in: commit, at: root), path: \.path, prefix: prefix)
    }
}

struct GitChangedFileTree<File: Equatable & Sendable, Row: View>: View {
    let changes: GitChangedFiles<File>
    let isSelected: (String) -> Bool
    @ViewBuilder let row: (File) -> Row
    @State private var collapsed: Set<String> = []

    var body: some View {
        ForEach(collapsed.isEmpty ? changes.expandedRows : changes.tree.visibleRows(collapsing: collapsed)) { entry in
            let tag = changes.prefix + entry.node.id
            GitChangedFileTreeRow(entry: entry, file: changes.byPath[entry.id],
                                  isCollapsed: collapsed.contains(entry.id), row: row) {
                if collapsed.contains(entry.id) { collapsed.remove(entry.id) }
                else { collapsed.insert(entry.id) }
            }
            .themedListRow(tag, selected: isSelected(tag))
            .listRowSeparator(.hidden)
        }
    }
}

private struct GitChangedFileTreeRow<File, Row: View>: View {
    let entry: GitPathTree.Row
    let file: File?
    let isCollapsed: Bool
    @ViewBuilder let row: (File) -> Row
    let toggle: () -> Void

    var body: some View {
        let node = entry.node
        let indent = CGFloat(entry.depth) * 16
        if node.isDirectory {
            HStack(spacing: 5) {
                Button(action: toggle) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isCollapsed ? "Expand \(node.name)" : "Collapse \(node.name)")
                GitFileIcon(name: node.name, isFolder: true)
                Text(verbatim: node.name).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text(node.fileCount, format: .number)
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(node.fileCount) changed files")
            }
            .padding(.leading, indent)
            .contentShape(Rectangle())
        } else if let file {
            row(file).padding(.leading, indent + 17)
        }
    }
}

struct GitFileIcon: View {
    let name: String
    var isFolder = false

    var body: some View {
        let type: UTType = isFolder ? .folder : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        Image(nsImage: NSWorkspace.shared.icon(for: type))
            .resizable()
            .scaledToFit()
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

/// A selected folder opens its contents in the detail pane. Choosing a file opens its diff or preview.
struct GitFolderContents: View {
    let folder: String
    let root: String
    let tree: GitPathTree
    var ignoreFile: ((String) -> Void)? = nil
    let selectFile: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(String(folder.dropLast()), systemImage: "folder")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(10)
            ClaudeThemeDivider()
            List(tree.filePaths(in: [folder]), id: \.self) { path in
                Button {
                    selectFile(path)
                } label: {
                    HStack(spacing: 6) {
                        GitFileIcon(name: path)
                        Text(verbatim: String(path.dropFirst(folder.count))).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(ClaudeTheme.textPrimary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
                .contextMenu {
                    GitFileSystemContextMenuItems(paths: [GitFileSystemActions.absolutePath(for: path, root: root)])
                    if let ignoreFile {
                        Divider()
                        Button("Add to .gitignore…") { ignoreFile(path) }
                    }
                }
            }
            .listStyle(.inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
