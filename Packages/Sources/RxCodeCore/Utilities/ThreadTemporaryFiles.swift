#if os(macOS)
import Darwin
import Foundation

/// A transcript can survive provider session renames. Its user message IDs
/// identify disposable workspaces without a separate path registry.
public struct ThreadTemporaryFiles: Sendable {
    public struct Item: Identifiable, Sendable, Equatable {
        public let url: URL
        public let id: String
        public let isDirectory: Bool
        public let isManaged: Bool
        fileprivate let modified: Date

        fileprivate init?(url: URL, managed: Bool, since start: Date, until end: Date) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_uid == geteuid() else { return nil }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1) else { return nil }
            let birth = info.st_birthtimespec
            let created = Date(timeIntervalSince1970: Double(birth.tv_sec) + Double(birth.tv_nsec) / 1e9)
            guard managed || (start <= created && created <= end) else { return nil }
            self.url = url
            self.id = "\(info.st_dev)-\(info.st_ino)-\(birth.tv_sec)-\(birth.tv_nsec)"
            self.isDirectory = kind == S_IFDIR
            self.isManaged = managed
            self.modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }

        /// Only measure upon review. du counts allocated blocks and does not
        /// follow symbolic links or descend into mounted filesystems.
        @concurrent public func allocatedBytes() async -> Int64? {
            guard !Task.isCancelled else { return nil }
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/du")
            process.arguments = ["-skx", url.path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                return await withTaskCancellationHandler {
                    process.waitUntilExit()
                    guard process.terminationStatus == 0,
                          let data = try? output.fileHandleForReading.readToEnd(),
                          let number = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).first,
                          let kilobytes = Int64(number) else { return nil }
                    return kilobytes * 1024
                } onCancel: {
                    if process.isRunning { process.terminate() }
                }
            } catch { return nil }
        }
    }

    private let personalRoot: URL
    private let sharedRoot: URL

    public init() {
        self.init(personalRoot: FileManager.default.temporaryDirectory, sharedRoot: URL(filePath: "/private/tmp"))
    }

    init(personalRoot: URL, sharedRoot: URL) {
        self.personalRoot = personalRoot
        self.sharedRoot = sharedRoot
    }

    public func workspace(for messageID: UUID) -> URL {
        personalRoot.appending(component: "rxcode-scratch-\(messageID.uuidString)", directoryHint: .isDirectory)
    }

    // Older agents used /tmp directly. Restrict suggestions to Rx-prefixed
    // top-level names in executed commands. Never interpret prose or tool output.
    private static func references(in messages: [ChatMessage]) -> Set<String> {
        let pattern = #/(?:^|[\s"'=:(])(?:/private)?/tmp/(rx(?:code)?-[A-Za-z0-9][A-Za-z0-9._-]*)(?=$|[/\s"';|&)])/#
        var names = Set<String>()
        for message in messages where message.role == .assistant {
            for tool in message.toolCalls where tool.isShellExecutionTool {
                guard let command = tool.shellCommandInvocation, command.contains("/tmp/rx") else { continue }
                for match in command.matches(of: pattern) {
                    names.insert(String(match.1))
                }
            }
        }
        return names
    }

    @concurrent public func candidates(
        messages: [ChatMessage], through end: Date,
        protectedPaths: [String] = [], activeThreads: [[ChatMessage]] = [],
        managedOnly: Bool = false
    ) async -> [Item] {
        let turns = messages.filter { $0.role == .user }
        guard let start = turns.first?.timestamp, !Task.isCancelled else { return [] }
        var managed = Set(turns.map { workspace(for: $0.id) })
        var legacy = managedOnly ? [] : Self.references(in: messages)
        managed = managed.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !managed.isEmpty || !legacy.isEmpty else { return [] }
        for other in activeThreads {
            managed.subtract(other.filter { $0.role == .user }.map { workspace(for: $0.id) })
            if !legacy.isEmpty { legacy.subtract(Self.references(in: other)) }
        }
        let urls = managed.union(legacy.map { sharedRoot.appending(component: $0, directoryHint: .notDirectory) })
        let items = urls.compactMap { Item(url: $0, managed: managed.contains($0), since: start, until: end) }
        guard !items.isEmpty else { return [] }
        let protected = Set(Set(protectedPaths).filter { !$0.isEmpty }.map {
            URL(filePath: $0).resolvingSymlinksInPath().path
        })
        return items.filter { item in
            let path = item.url.resolvingSymlinksInPath().path
            return !protected.contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
                && !FileManager.default.fileExists(atPath: path + "/.git")
        }.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
    }

    /// Manual cleanup requires confirmation. Opt-in hooks may select only managed
    /// scratch folders. Recheck identities and protected paths before removing.
    @concurrent public func moveToTrash(
        _ selected: [Item], messages: [ChatMessage], through end: Date,
        protectedPaths: [String] = [], activeThreads: [[ChatMessage]] = [],
        canMove: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> [Item] {
        await remove(
            selected, permanently: false, messages: messages, through: end,
            protectedPaths: protectedPaths, activeThreads: activeThreads, canProceed: canMove
        )
    }

    /// Permanently deletes confirmed temporary items after rechecking identities
    /// and protected paths.
    @concurrent public func delete(
        _ selected: [Item], messages: [ChatMessage], through end: Date,
        protectedPaths: [String] = [], activeThreads: [[ChatMessage]] = [],
        canDelete: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> [Item] {
        await remove(
            selected, permanently: true, messages: messages, through: end,
            protectedPaths: protectedPaths, activeThreads: activeThreads, canProceed: canDelete
        )
    }

    @concurrent private func remove(
        _ selected: [Item], permanently: Bool, messages: [ChatMessage], through end: Date,
        protectedPaths: [String], activeThreads: [[ChatMessage]],
        canProceed: (@MainActor @Sendable () -> Bool)?
    ) async -> [Item] {
        let current = await candidates(
            messages: messages, through: end, protectedPaths: protectedPaths, activeThreads: activeThreads,
            managedOnly: selected.allSatisfy(\.isManaged)
        )
        var removed = [Item]()
        for item in selected {
            if let canProceed, await !canProceed() { break }
            guard !Task.isCancelled, current.contains(item),
                  Item(url: item.url, managed: item.isManaged, since: .distantPast, until: .distantFuture) == item else { continue }
            do {
                if permanently {
                    try FileManager.default.removeItem(at: item.url)
                } else {
                    try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                }
                removed.append(item)
            } catch { continue }
        }
        return removed
    }
}
#endif
