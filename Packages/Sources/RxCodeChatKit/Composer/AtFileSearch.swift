#if os(macOS)
import Foundation
import SwiftUI
import RxCodeCore

nonisolated struct AtFileEntry: Sendable {
    let name: String
    let directory: String
    let relativePath: String
    let searchableName: String
    let searchablePath: String

    init(name: String, relativePath: String) {
        self.name = name
        self.directory = (relativePath as NSString).deletingLastPathComponent
        self.relativePath = relativePath
        self.searchableName = name.lowercased()
        self.searchablePath = relativePath.lowercased()
    }
    @MainActor var icon: String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "js", "jsx", "ts", "tsx": return "chevron.left.forwardslash.chevron.right"
        case "json": return "curlybraces"
        case "md", "txt": return "doc.text"
        case "png", "jpg", "jpeg", "svg", "pdf": return "photo"
        case "css", "scss": return "paintbrush"
        case "html": return "globe"
        case "yaml", "yml", "toml": return "gearshape"
        default: return "doc"
        }
    }

    @MainActor var iconColor: Color {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .orange
        case "js", "jsx": return .yellow
        case "ts", "tsx": return .blue
        case "json": return ClaudeTheme.statusSuccess
        case "css", "scss": return .pink
        case "html": return ClaudeTheme.statusError
        case "png", "jpg", "jpeg", "svg", "pdf": return .purple
        default: return ClaudeTheme.textTertiary
        }
    }
}

@MainActor
enum AtFileSearch {
    private nonisolated static let ignoredNames: Set<String> = [
        ".git", ".build", ".swiftpm", "DerivedData",
        "node_modules", ".DS_Store", "Pods",
        "xcuserdata", ".xcodeproj", ".xcworkspace",
    ]

    // Prefetch and searches share one background scan per checkout.
    private static var indexes: [String: Task<[AtFileEntry], Never>] = [:]

    static func prefetch(projectPath: String) {
        guard indexes[projectPath] == nil else { return }
        indexes[projectPath] = Task.detached(priority: .utility) {
            var files: [AtFileEntry] = []
            collectFiles(in: URL(fileURLWithPath: projectPath, isDirectory: true),
                         relativeDirectory: "", depth: 0, into: &files)
            return files
        }
    }

    static func search(query: String, projectPath: String, maxResults: Int = 20) async -> [AtFileEntry] {
        guard maxResults > 0 else { return [] }
        prefetch(projectPath: projectPath)
        guard let files = await indexes[projectPath]?.value, !Task.isCancelled else { return [] }
        return await matches(in: files, query: query.lowercased(), limit: maxResults)
    }

    @concurrent
    private static func matches(in files: [AtFileEntry], query: String, limit: Int) async -> [AtFileEntry] {
        guard !query.isEmpty else { return Array(files.prefix(limit)) }
        var nameMatches: [AtFileEntry] = []
        var pathMatches: [AtFileEntry] = []

        for file in files {
            guard !Task.isCancelled else { return [] }
            if file.searchableName.contains(query) {
                nameMatches.append(file)
                if nameMatches.count == limit { return nameMatches }
            } else if pathMatches.count < limit, file.searchablePath.contains(query) {
                pathMatches.append(file)
            }
        }

        return nameMatches + pathMatches.prefix(limit - nameMatches.count)
    }

    private nonisolated static func collectFiles(
        in directory: URL,
        relativeDirectory: String,
        depth: Int,
        into files: inout [AtFileEntry]
    ) {
        guard depth <= 6 else { return }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }

        let entries = urls.map { (url: $0, name: $0.lastPathComponent) }
            .filter { !ignoredNames.contains($0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        for (url, name) in entries {
            let relativePath = relativeDirectory.isEmpty ? name : relativeDirectory + "/" + name
            let values = try? url.resourceValues(forKeys: keys)
            var isDirectory = ObjCBool(values?.isDirectory == true)
            if values == nil || values?.isSymbolicLink == true {
                _ = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            }
            if isDirectory.boolValue {
                collectFiles(in: url, relativeDirectory: relativePath, depth: depth + 1, into: &files)
            } else {
                files.append(AtFileEntry(name: name, relativePath: relativePath))
            }
        }
    }
}
#endif
