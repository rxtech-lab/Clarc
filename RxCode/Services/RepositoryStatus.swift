import Foundation
import RxCodeCore

nonisolated struct GitChangeFile: Identifiable, Hashable, Sendable {
    var id: String { displayPath }
    let path: String        // absolute path
    let displayPath: String // path relative to repo
    let statusChar: Character
    let originalPath: String?
    let diffMode: PreviewFile.GitDiffMode
    var lineChanges: GitLineChanges?
    var untrackedModificationDate: Date?
    var pathspecs: [String] { [displayPath] + (originalPath.map { [$0] } ?? []) }

    var name: String {
        (displayPath as NSString).lastPathComponent
    }

    var parentDirectory: String {
        (displayPath as NSString).deletingLastPathComponent
    }
}

nonisolated struct GitChangesSnapshot: Equatable, Sendable {
    struct Trees: Equatable, Sendable {
        let unstaged: GitChangedFiles<GitChangeFile>
        let staged: GitChangedFiles<GitChangeFile>
    }

    let unstaged: [GitChangeFile]
    let staged: [GitChangeFile]
    var trees: Trees?
    var changedPathCount: Int = 0

    static func == (lhs: Self, rhs: Self) -> Bool {
        // The tree and lookup data are derived from these file lists.
        (lhs.trees == nil) == (rhs.trees == nil) && lhs.unstaged == rhs.unstaged && lhs.staged == rhs.staged
    }
}

@concurrent func loadAllChangedFiles(at projectPath: String, includeFileTrees: Bool) async throws -> GitChangesSnapshot {
    let raw = try await GitHelper.readOutput(["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"], at: projectPath, timeout: 60)
    let files = parsePorcelainZ(raw, projectPath: projectPath)
    guard includeFileTrees else { return GitChangesSnapshot(unstaged: files.unstaged, staged: files.staged) }
    async let stagedCounts = files.staged.isEmpty ? [:] : GitRepositoryLoader.workingLineChanges(staged: true, at: projectPath)
    async let unstagedCounts = files.unstaged.contains { $0.diffMode == .unstaged }
        ? GitRepositoryLoader.workingLineChanges(staged: false, at: projectPath) : [:]
    let (staged, unstaged) = await (stagedCounts, unstagedCounts)
    func withCounts(_ input: GitChangeFile, counts: [String: GitLineChanges]) -> GitChangeFile {
        var file = input
        file.lineChanges = counts[file.displayPath]
        // Untracked files are absent from git diff. Read their stats only when the row is visible.
        if file.diffMode == .untracked,
           let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
           let type = attributes[.type] as? FileAttributeType, type == .typeRegular || type == .typeSymbolicLink {
            file.untrackedModificationDate = attributes[.modificationDate] as? Date
        }
        return file
    }
    let index = files.staged.map { withCounts($0, counts: staged) }
    let worktree = files.unstaged.map { withCounts($0, counts: unstaged) }
    let trees = GitChangesSnapshot.Trees(unstaged: GitChangedFiles(worktree, path: \.displayPath, prefix: "u:"),
                                         staged: GitChangedFiles(index, path: \.displayPath, prefix: "s:"))
    let changedPathCount = worktree.count + index.count - worktree.lazy.filter {
        trees.staged.byPath[$0.displayPath] != nil
    }.count
    return GitChangesSnapshot(unstaged: worktree, staged: index, trees: trees, changedPathCount: changedPathCount)
}

/// Parses `git status --porcelain=v1 -z` output into both unstaged and staged
/// file lists. Entries are NUL-terminated; renames have an extra NUL-terminated
/// "old path" record.
nonisolated func parsePorcelainZ(_ raw: String, projectPath: String) -> (unstaged: [GitChangeFile], staged: [GitChangeFile]) {
    var unstaged: [GitChangeFile] = []
    var staged: [GitChangeFile] = []
    let tokens = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    var i = 0
    while i < tokens.count {
        let entry = tokens[i]
        i += 1
        guard entry.count >= 3 else { continue }
        let chars = Array(entry)
        let indexChar = chars[0]
        let worktreeChar = chars[1]
        let displayPath = String(entry.dropFirst(3))

        let isUntracked = (indexChar == "?" && worktreeChar == "?")
        var originalPath: String?
        if ("RC".contains(indexChar) || "RC".contains(worktreeChar)), i < tokens.count {
            originalPath = tokens[i]
            i += 1
        }

        let absolute = (projectPath as NSString).appendingPathComponent(displayPath)

        // Unstaged includes untracked files and any worktree-side change.
        if isUntracked || (worktreeChar != " " && worktreeChar != "?") {
            let statusChar: Character = isUntracked ? "?" : worktreeChar
            let diffMode: PreviewFile.GitDiffMode = isUntracked ? .untracked : .unstaged
            unstaged.append(GitChangeFile(
                path: absolute,
                displayPath: displayPath,
                statusChar: statusChar,
                originalPath: worktreeChar == "R" ? originalPath : nil,
                diffMode: diffMode
            ))
        }

        // Staged: anything with an index-side change other than '?'.
        if !isUntracked, indexChar != " " {
            staged.append(GitChangeFile(
                path: absolute,
                displayPath: displayPath,
                statusChar: indexChar,
                originalPath: indexChar == "R" ? originalPath : nil,
                diffMode: .staged
            ))
        }
    }
    let sort: ([GitChangeFile]) -> [GitChangeFile] = { files in
        files.sorted { $0.displayPath.localizedStandardCompare($1.displayPath) == .orderedAscending }
    }
    return (sort(unstaged), sort(staged))
}

nonisolated struct GitWorkingTree: Sendable, Equatable {
    let root: String
    let head: String
    let headCommit: String?
    let upstream: GitHelper.UpstreamStatus?
    let changes: GitChangesSnapshot

    var isDetached: Bool { upstream == nil }
}

nonisolated enum RepositoryState: Sendable, Equatable {
    case loading, notRepository
    case unavailable(String)
    case ready(GitWorkingTree)

    @concurrent static func load(at path: String, includeFileTrees: Bool = false) async -> Self {
        do {
            guard let root = try await GitHelper.workingTreeRoot(at: path) else { return .notRepository }
            async let changes = loadAllChangedFiles(at: root, includeFileTrees: includeFileTrees)
            async let tracking = GitHelper.readUpstreamStatus(at: root)
            async let revision = GitHelper.headCommit(at: root)
            let (files, upstream, headCommit) = try await (changes, tracking, revision)
            let head: String
            if let upstream {
                head = upstream.branch
            } else {
                head = try await GitHelper.readOutput(["rev-parse", "--short", "HEAD"], at: root, timeout: 5)
                    .trimmingCharacters(in: .newlines)
            }
            return .ready(GitWorkingTree(root: root, head: head, headCommit: headCommit, upstream: upstream, changes: files))
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    static func gitPath(_ args: [String], at path: String) async -> String? {
        guard let raw = try? await GitHelper.readOutput(["rev-parse"] + args, at: path, timeout: 5), !raw.isEmpty else { return nil }
        return raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
    }
}

/// Window-scoped so the sidebar and inspector share a snapshot of the same checkout.
@MainActor @Observable
final class RepositoryStatus {
    private final class SelectedFolderAccess {
        let url: URL

        init?(_ url: URL) {
            guard url.startAccessingSecurityScopedResource() else { return nil }
            self.url = url
        }

        deinit { url.stopAccessingSecurityScopedResource() }
    }

    private let includeFileTrees: Bool
    @ObservationIgnored private var selectedFolderAccess: SelectedFolderAccess?
    private(set) var path: String?
    private(set) var state: RepositoryState = .loading
    private(set) var unchangedRefreshRevision = 0
    @ObservationIgnored private var nextRequest = 0
    @ObservationIgnored private var lastAppliedRequest = 0

    init(includeFileTrees: Bool = false) {
        self.includeFileTrees = includeFileTrees
    }

    func reopen(_ url: URL, for directory: String) async -> String? {
        guard path == directory else { return nil }
        let access = SelectedFolderAccess(url)
        let expected = URL(fileURLWithPath: directory, isDirectory: true)
        guard url.resolvingSymlinksInPath().standardizedFileURL.path == expected.resolvingSymlinksInPath().standardizedFileURL.path else {
            return "Choose the project folder at \(directory)."
        }
        if let access { selectedFolderAccess = access }
        await refresh(at: directory)
        return nil
    }

    func initialize(at directory: String) async -> String? {
        guard path == directory, state == .notRepository else { return nil }
        let failure = await GitHelper.initRepository(at: directory)
        await refresh(at: directory)
        return failure.map { "\(directory)\n\($0)" }
    }

    func refresh(at directory: String) async {
        guard path == directory else { return }
        nextRequest += 1
        let request = nextRequest
        let result = await RepositoryState.load(at: directory, includeFileTrees: includeFileTrees)
        // A watcher may start another read during a post-action refresh. Publish this
        // result before returning unless a newer result has already reached the UI.
        guard !Task.isCancelled, request > lastAppliedRequest, path == directory else { return }
        lastAppliedRequest = request
        if state != result {
            state = result
        } else if includeFileTrees {
            unchangedRefreshRevision += 1
        }
    }

    func observe(_ directory: String?) async {
        guard !Task.isCancelled else { return }
        if path != directory { selectedFolderAccess = nil }
        path = directory
        state = .loading
        lastAppliedRequest = nextRequest
        guard let directory else { return }
        let watcher = DirectoryWatcher()
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let notify: @Sendable () -> Void = { continuation.yield(()) }
        var root: String?
        var externalGitDirectory: URL?
        var retry: Task<Void, Never>?
        await watcher.watch(url: URL(fileURLWithPath: directory), onChange: notify)
        notify()
        for await _ in events {
            guard !Task.isCancelled else { break }
            await refresh(at: directory)
            guard !Task.isCancelled, path == directory else { break }
            let newRoot: String? = if case .ready(let tree) = state { tree.root } else { nil }
            let rootChanged = root != newRoot
            if rootChanged {
                await watcher.unwatchAll()
                root = newRoot
                externalGitDirectory = nil
                if let root, let metadata = await RepositoryState.gitPath(["--path-format=absolute", "--git-common-dir"], at: root),
                   !metadata.hasPrefix(root + "/") {
                    externalGitDirectory = URL(fileURLWithPath: metadata)
                }
            }
            // Re-register after a root event. A missing mount may produce no further events.
            var watching = await watcher.watch(url: URL(fileURLWithPath: root ?? directory), onChange: notify)
            if let externalGitDirectory {
                let watchingMetadata = await watcher.watch(url: externalGitDirectory, onChange: notify)
                watching = watching && watchingMetadata
            }
            retry?.cancel()
            if case .unavailable = state { watching = false }
            if !watching {
                retry = Task {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    notify()
                }
            } else if rootChanged {
                // Include changes made while moving the watch to the discovered checkout.
                notify()
            }
        }
        retry?.cancel()
        continuation.finish()
        await watcher.unwatchAll()
    }
}
