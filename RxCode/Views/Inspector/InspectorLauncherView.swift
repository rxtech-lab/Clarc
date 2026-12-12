import RxCodeCore
import SwiftUI

/// The New Tab page: search project files or enter a URL, or choose what the
/// tab becomes.
struct InspectorLauncherView: View {
    let tabID: UUID

    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(WorkspaceDesignSession.self) private var design
    @State private var query = ""
    @State private var results: [URL] = []
    @FocusState private var searchFocused: Bool

    private var projectRoot: URL? {
        windowState.selectedProject.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                searchField
                if !results.isEmpty {
                    resultList
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("Open")
                        .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                        ForEach(destinations, id: \.self) { kind in
                            card(for: kind)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 28)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeTheme.background)
        .task(id: query) { await search() }
        .onAppear { searchFocused = true }
        .accessibilityIdentifier("inspector-launcher")
    }

    // MARK: - Search

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(ClaudeTheme.textTertiary)
            TextField("Search files or enter a URL", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit(submit)
                .accessibilityIdentifier("inspector-launcher-search")
        }
        .font(.system(size: ClaudeTheme.size(13)))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(ClaudeTheme.surfaceSecondary, in: Capsule())
        .overlay { Capsule().strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 0.5) }
    }

    private var resultList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(results, id: \.self) { url in
                Button { openFile(url) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(ClaudeTheme.textTertiary)
                        Text(url.lastPathComponent)
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(1)
                        Text(relativeDirectory(of: url))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: ClaudeTheme.size(12)))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(ClaudeTheme.surfaceSecondary.opacity(0.6), in: .rect(cornerRadius: 10))
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, Self.explicitWebURL(from: text) == nil, let root = projectRoot else {
            results = []
            return
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let found = await Task.detached(priority: .userInitiated) {
            InspectorFileSearch.files(in: root, matching: text, limit: 8)
        }.value
        if !Task.isCancelled { results = found }
    }

    private func submit() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let url = Self.explicitWebURL(from: text) {
            openWeb(url)
        } else if let file = results.first {
            openFile(file)
        } else if let url = Self.hostURL(from: text) {
            openWeb(url)
        }
    }

    private func openWeb(_ url: URL) {
        let browser = design.inspectorBrowser
        windowState.inspectorLayout.tabs.replace(tabID, with: .browser)
        browser.open(url)
    }

    private func openFile(_ url: URL) {
        let preview = design.preview
        windowState.inspectorLayout.tabs.replace(tabID, with: .preview)
        Task { await preview.open(.document(url)) }
    }

    private func relativeDirectory(of url: URL) -> String {
        guard let root = projectRoot?.standardizedFileURL.path else { return "" }
        let directory = url.deletingLastPathComponent().standardizedFileURL.path
        guard directory.hasPrefix(root) else { return directory }
        return String(directory.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// A URL with an explicit web scheme, or a local server address.
    static func explicitWebURL(from text: String) -> URL? {
        guard !text.contains(where: \.isWhitespace) else { return nil }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https", url.host != nil {
            return url
        }
        if text.range(of: #"^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?(/.*)?$"#, options: .regularExpression) != nil {
            return URL(string: "http://" + text)
        }
        return nil
    }

    /// A bare host such as `example.com/docs`, used when no file matches.
    static func hostURL(from text: String) -> URL? {
        guard text.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(:\d+)?(/\S*)?$"#,
                         options: .regularExpression) != nil else { return nil }
        return URL(string: "https://" + text)
    }

    // MARK: - Destinations

    private var destinations: [InspectorTabKind] {
        var kinds: [InspectorTabKind] = [.sideChat(InspectorSideChat(parentSessionID: "")), .browser, .preview,
                                         .tool(.terminal), .tool(.run), .tool(.views)]
        if ExtensionFeatures.isV2Enabled { kinds.append(.tool(.extensions)) }
        return kinds
    }

    private func card(for kind: InspectorTabKind) -> some View {
        let parent = windowState.currentSessionId
        let unavailable = kind.sideChat != nil && parent == nil
        return Button {
            if kind.sideChat != nil {
                guard let parent else { return }
                windowState.inspectorLayout.tabs.replace(tabID, with: .sideChat(InspectorSideChat(parentSessionID: parent)))
            } else {
                windowState.inspectorLayout.tabs.replace(tabID, with: kind)
            }
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: kind.icon)
                    .font(.system(size: ClaudeTheme.size(16), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.title)
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    if unavailable {
                        Text("Start a conversation first")
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
            .padding(14)
            .background(ClaudeTheme.surfaceSecondary.opacity(0.7), in: .rect(cornerRadius: 14))
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(unavailable)
        .opacity(unavailable ? 0.55 : 1)
        .accessibilityIdentifier("inspector-launcher-\(kind.titleText.lowercased().replacingOccurrences(of: " ", with: "-"))")
    }
}

/// Finds project files whose names contain a query, skipping dependency and build folders.
enum InspectorFileSearch {
    nonisolated private static let skippedDirectories: Set<String> = [
        "node_modules", ".build", "build", "DerivedData", "Pods", ".git", "dist", ".next", "vendor",
    ]

    nonisolated static func files(in root: URL, matching query: String, limit: Int, scanLimit: Int = 40_000) -> [URL] {
        let needle = query.lowercased()
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var prefixMatches: [URL] = []
        var otherMatches: [URL] = []
        var scanned = 0
        for case let url as URL in enumerator {
            scanned += 1
            if scanned > scanLimit { break }
            let name = url.lastPathComponent
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if skippedDirectories.contains(name) { enumerator.skipDescendants() }
                continue
            }
            let lower = name.lowercased()
            if lower.hasPrefix(needle) {
                prefixMatches.append(url)
                if prefixMatches.count >= limit { break }
            } else if lower.contains(needle), otherMatches.count < limit {
                otherMatches.append(url)
            }
        }
        return Array((prefixMatches + otherMatches).prefix(limit))
    }
}
