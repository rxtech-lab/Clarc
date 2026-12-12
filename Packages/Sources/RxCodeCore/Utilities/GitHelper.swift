import Foundation

#if os(macOS)
import Darwin

public enum GitHelper {
    private static let deadlineQueue = DispatchQueue(label: "RxCode.git.deadlines", qos: .userInitiated)

    /// Environment for `/usr/bin/git` subprocesses. Augments PATH with the
    /// standard Homebrew and system bin directories so git can locate
    /// auxiliary tools (gpg for signed commits, ssh, credential helpers, etc.)
    /// even when the app's inherited PATH is sparse.
    private static func gitEnvironment() -> [String: String] {
        let extraPaths = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? ""
        let existingSegments = existingPath.split(separator: ":").map(String.init)
        var merged = existingSegments
        for p in extraPaths where !merged.contains(p) {
            merged.append(p)
        }
        env["PATH"] = merged.joined(separator: ":")
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_PAGER"] = ""
        env["PAGER"] = ""
        return env
    }

    /// Captured result of a finished git subprocess.
    struct ProcessOutput: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data

        var combinedTrimmed: String {
            let combined = String(decoding: stdout, as: UTF8.self) + String(decoding: stderr, as: UTF8.self)
            return combined.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    private struct CommandFailure: LocalizedError {
        let status: Int32
        let message: String
        var errorDescription: String? { message }
    }

    /// Runs `/usr/bin/git` off the caller's executor and drains stdout/stderr
    /// *concurrently* with the process (and feeds `input` on its own thread).
    ///
    /// Waiting for exit before reading is a deadlock: once git writes more than
    /// the 64 KB pipe buffer (a large `git status --untracked-files=all`,
    /// `git diff`, or `check-ignore` over many paths) it blocks on write and
    /// never exits, so the await never returns — which wedged every caller
    /// queued behind it (e.g. the workspace change tracker actor, and with it
    /// every new agent stream in that workspace).
    private static func executeReportingErrors(
        _ args: [String],
        at path: String,
        input: Data? = nil,
        environment overrides: [String: String] = [:],
        timeout: TimeInterval? = nil
    ) async throws -> ProcessOutput {
        let deadline = timeout.map { DispatchTime.now() + $0 }
        let environment = gitEnvironment().merging(overrides) { _, override in override }
        return try await withCheckedThrowingContinuation { continuation in
            let completion = Completion { continuation.resume(with: $0) }
            let process = Process()
            // Process.run() is synchronous. Keep launches off the caller's executor
            // and serialize a timed process's launch with its termination.
            let launchQueue = deadline == nil ? DispatchQueue.global(qos: .userInitiated)
                : DispatchQueue(label: "RxCode.git.launch", qos: .userInitiated)
            if let deadline {
                deadlineQueue.asyncAfter(deadline: deadline) {
                    let error = CommandFailure(status: -1, message: "Git timed out while reading \(path).")
                    guard completion.finish(.failure(error)) else { return }
                    launchQueue.async { terminateIfRunning(process) }
                }
            }
            launchQueue.async {
                guard completion.isPending else { return }
                start(process, args: args, at: path, environment: environment, input: input, completion: completion)
            }
        }
    }

    static func execute(_ args: [String], at path: String, input: Data? = nil) async -> ProcessOutput? {
        try? await executeReportingErrors(args, at: path, input: input)
    }

    /// Resumes its continuation exactly once, whichever of exit or deadline wins.
    private final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: ((Result<ProcessOutput, Error>) -> Void)?
        init(_ handler: @escaping (Result<ProcessOutput, Error>) -> Void) { self.handler = handler }
        var isPending: Bool { lock.withLock { handler != nil } }

        @discardableResult
        func finish(_ result: Result<ProcessOutput, Error>) -> Bool {
            lock.lock()
            let handler = self.handler
            self.handler = nil
            lock.unlock()
            guard let handler else { return false }
            handler(result)
            return true
        }
    }

    private static func terminateIfRunning(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        // A command blocked on a mount or credential helper may ignore SIGTERM.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// Launches git without parking any thread while it runs.
    ///
    /// The previous version blocked a `DispatchQueue.global` worker on a
    /// `DispatchGroup` while dispatching its pipe readers to that same pool.
    /// With ~64 git calls in flight (many projects polling status/branch/CI),
    /// every worker became a waiter, the readers were never scheduled, git
    /// output was never drained, and the exhausted pool starved the whole app
    /// (Source Control stuck on "Checking repository…", tools and new chats
    /// hanging). Pipes are drained with readability sources and exit is
    /// observed through `terminationHandler`, so nothing waits on a thread.
    private static func start(
        _ process: Process,
        args: [String],
        at path: String,
        environment: [String: String],
        input: Data?,
        completion: Completion
    ) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        // Let Git enter the checkout so a missing or denied directory produces
        // its real error on stderr, and a slow mount is covered by the deadline.
        process.arguments = ["-C", path] + args
        process.environment = environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = input == nil ? nil : Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe ?? FileHandle.nullDevice

        let group = DispatchGroup()
        let out = DataBox()
        let err = DataBox()
        for (pipe, box) in [(outPipe, out), (errPipe, err)] {
            group.enter()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    group.leave()
                } else {
                    box.data.append(chunk)
                }
            }
        }
        group.enter()
        process.terminationHandler = { _ in group.leave() }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            completion.finish(.failure(error))
            return
        }

        if let inPipe, let input {
            // A blocking write may wait on git; keep it off the shared pool.
            let writer = inPipe.fileHandleForWriting
            // Git can reject a command before reading the pathspecs.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            Thread.detachNewThread {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }

        group.notify(queue: .global(qos: .userInitiated)) {
            completion.finish(.success(ProcessOutput(status: process.terminationStatus, stdout: out.data, stderr: err.data)))
        }
    }

    public static func run(_ args: [String], at path: String, environment: [String: String] = [:], timeout: TimeInterval? = nil) async -> String? {
        try? await readOutput(args, at: path, environment: environment, timeout: timeout)
    }

    public static func readOutput(_ args: [String], at path: String, environment: [String: String] = [:], timeout: TimeInterval? = nil) async throws -> String {
        let output = try await executeReportingErrors(args, at: path, environment: environment, timeout: timeout)
        guard output.status == 0 else {
            let detail = output.combinedTrimmed
            throw CommandFailure(status: output.status, message: detail.isEmpty ? "Git exited with status \(output.status)." : detail)
        }
        guard let text = String(data: output.stdout, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return text
    }

    /// Returns nil only for an accessible directory outside a working tree.
    @concurrent public static func workingTreeRoot(at path: String) async throws -> String? {
        do {
            let raw = try await readOutput(["rev-parse", "--show-toplevel"], at: path, environment: ["LC_ALL": "C"], timeout: 5)
            return raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
        } catch let failure as CommandFailure {
            guard failure.status == 128,
                  failure.message.hasPrefix("fatal: not a git repository (or any of the parent directories)") ||
                  failure.message.hasPrefix("fatal: not a git repository (or any parent up to mount point")
            else { throw failure }

            // Git can give the same diagnostic for unreadable or broken metadata.
            // Check directory enumeration and distinguish a missing marker from a failed lookup.
            guard let directory = opendir(path) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { closedir(directory) }
            errno = 0
            if readdir(directory) == nil, errno != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            var folder = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            while true {
                let marker = folder.appendingPathComponent(".git").path
                var attributes = stat()
                if lstat(marker, &attributes) == 0 {
                    throw CommandFailure(status: failure.status, message: "Git could not read the repository metadata at \(marker).\n\(failure.message)")
                }
                guard errno == ENOENT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                if folder.path == "/" { return nil }
                folder.deleteLastPathComponent()
            }
        }
    }

    static func checkIgnoredPaths(_ paths: Set<String>, at gitRoot: String) async -> Set<String>? {
        guard !paths.isEmpty else { return [] }
        let payload = Data((paths.joined(separator: "\0") + "\0").utf8)
        guard let output = await execute(["check-ignore", "-z", "--stdin"], at: gitRoot, input: payload),
              output.status == 0 || output.status == 1 else { return nil }
        return Set(String(decoding: output.stdout, as: UTF8.self).split(separator: "\0").map(String.init))
    }

    /// Resolves the current ignore rules for absolute change paths in this worktree.
    public static func ignoredChangePaths(_ paths: Set<String>, at directory: String) async -> Set<String> {
        guard !paths.isEmpty,
              let rootOutput = await run(["rev-parse", "--show-toplevel"], at: directory) else { return [] }
        let rootPath = rootOutput.hasSuffix("\n") ? String(rootOutput.dropLast()) : rootOutput
        let gitRoot = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = gitRoot.hasSuffix("/") ? gitRoot : gitRoot + "/"
        let byGitPath = Dictionary(grouping: paths) { path in
            let url = URL(fileURLWithPath: path).standardizedFileURL
            return url.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(url.lastPathComponent).path
        }
        let candidates = Set(byGitPath.keys.filter { $0.hasPrefix(prefix) })
        guard var ignored = await checkIgnoredPaths(candidates, at: gitRoot) else { return [] }

        // An absent path removed from the index represents a tracked deletion.
        let absent = ignored.filter { !FileManager.default.fileExists(atPath: $0) }
        if !absent.isEmpty,
           let deleted = await run(["diff", "--cached", "--no-renames", "--diff-filter=D", "--name-only", "-z"], at: gitRoot) {
            ignored.subtract(deleted.split(separator: "\0").map { prefix + String($0) }.filter { absent.contains($0) })
        }
        return Set(ignored.flatMap { byGitPath[$0] ?? [] })
    }

    public static func currentBranch(at path: String) async -> String? {
        try? await readBranch(at: path)
    }

    private static func readBranch(at path: String) async throws -> String? {
        do {
            return try await readOutput(["symbolic-ref", "--quiet", "--short", "HEAD"], at: path, timeout: 5)
                .trimmingCharacters(in: .newlines)
        } catch let failure as CommandFailure where failure.status == 1 {
            return nil // Detached HEAD.
        }
    }

    /// Returns the checked-out commit ID, or nil before the first commit.
    public static func headCommit(at path: String) async -> String? {
        await run(["rev-parse", "--verify", "--quiet", "HEAD"], at: path, timeout: 5)?
            .trimmingCharacters(in: .newlines)
    }

    /// Initializes an accessible folder outside a working tree. All entry points,
    /// including requests from a paired device, recheck immediately before writing.
    public static func initRepository(at path: String) async -> String? {
        do {
            guard try await workingTreeRoot(at: path) == nil else { return nil }
            try Task.checkCancellation()
            return await runWithError(["init"], at: path)
        } catch {
            return error.localizedDescription
        }
    }

    /// Checks out an existing branch at `path`. Returns the combined git output
    /// on failure, or nil on success.
    public static func checkout(branch: String, at path: String) async -> String? {
        await runWithError(["checkout", branch], at: path)
    }

    /// Creates a new branch and checks it out (`git checkout -b <branch> [fromRef]`)
    /// at `path`. Returns the combined git output on failure, or nil on success.
    public static func createBranch(_ branch: String, at path: String, fromRef: String? = nil) async -> String? {
        var args = ["checkout", "-b", branch]
        if let fromRef, !fromRef.isEmpty { args.append(fromRef) }
        return await runWithError(args, at: path)
    }

    /// Stages the given paths (`git add --`). Returns nil on success or the
    /// combined output on failure.
    public static func stage(paths: [String], at repoPath: String) async -> String? {
        await updateIndex(with: ["add"], paths: paths, at: repoPath)
    }

    /// Omitting the revision also supports unstaging before the repository's first commit.
    public static func unstage(paths: [String], at repoPath: String) async -> String? {
        await updateIndex(with: ["reset", "-q"], paths: paths, at: repoPath)
    }

    @concurrent private static func updateIndex(with command: [String], paths: [String], at repoPath: String) async -> String? {
        guard !paths.isEmpty else { return nil }
        // NUL-delimited input preserves literal filenames and avoids the process argument limit.
        var input = Data()
        for path in Set(paths) {
            input.append(contentsOf: path.utf8)
            input.append(0)
        }
        let args = ["--literal-pathspecs"] + command + ["--pathspec-from-file=-", "--pathspec-file-nul"]
        let failure = await runWithError(args, at: repoPath, input: input)
        guard includeCommandInFailure, let failure else { return failure }
        return "\(failure)\nPaths: \(diagnosticArguments(paths))"
    }

    /// Commits the staged index with the given message. Returns nil on success
    /// or the combined git output on failure.
    public static func commit(message: String, at repoPath: String) async -> String? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Empty commit message" }
        return await runWithError(["commit", "-m", trimmed], at: repoPath)
    }

    /// Returns the staged diff (`git diff --cached`). Empty string when nothing
    /// is staged.
    public static func stagedDiff(at repoPath: String) async -> String {
        await run(["diff", "--cached", "--no-color"], at: repoPath) ?? ""
    }

    /// Returns the staged diff stat (`git diff --cached --stat`). Compact
    /// per-file summary of additions and deletions — safe to include even when
    /// the full diff is too large to send to a model.
    public static func stagedStat(at repoPath: String) async -> String {
        await run(["diff", "--cached", "--stat", "--no-color"], at: repoPath) ?? ""
    }

    /// Opt in for repairable operations only. Nested workflow steps can fail
    /// independently, so report the command at the point of failure.
    @TaskLocal public static var includeCommandInFailure = false

    private static func diagnosticCommand(_ args: [String]) -> String {
        var arguments = args
        if let command = args.first, ["commit", "tag", "stash"].contains(command),
           let flag = args.firstIndex(of: "-m"), args.indices.contains(flag + 1) {
            arguments[flag + 1] = "<message>"
        }
        if args.starts(with: ["remote", "add"]), args.count >= 4 {
            arguments[args.count - 1] = "<url>"
        }
        return "git " + diagnosticArguments(arguments)
    }

    private static func diagnosticArguments(_ arguments: [String]) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:=+@"))
        let displayed = arguments.prefix(32).map { arg in
            !arg.isEmpty && arg.unicodeScalars.allSatisfy(safe.contains) ? arg : GitRebasePlan.shellQuoted(arg)
        }
        return displayed.joined(separator: " ") + (arguments.count > displayed.count ? " …" : "")
    }

    /// Runs a git command and returns nil on success or combined stdout+stderr
    /// trimmed on non-zero exit.
    public static func runWithError(
        _ args: [String],
        at path: String,
        environment: [String: String] = [:]
    ) async -> String? {
        await runWithError(args, at: path, input: nil, environment: environment)
    }

    private static func runWithError(
        _ args: [String],
        at path: String,
        input: Data?,
        environment: [String: String] = [:]
    ) async -> String? {
        let output: ProcessOutput
        do { output = try await executeReportingErrors(args, at: path, input: input, environment: environment) }
        catch {
            guard includeCommandInFailure else { return error.localizedDescription }
            return "\(diagnosticCommand(args))\n\(error.localizedDescription)"
        }
        if output.status == 0 { return nil }
        let trimmed = output.combinedTrimmed
        if includeCommandInFailure {
            let command = "\(diagnosticCommand(args)) (exit \(output.status))"
            return trimmed.isEmpty ? command : "\(command)\n\(trimmed)"
        }
        return trimmed.isEmpty ? "git \(args.first ?? "") exited \(output.status)" : trimmed
    }

    /// Snapshot of the current branch's relationship to its upstream remote.
    public struct UpstreamStatus: Sendable, Equatable {
        public let branch: String
        /// Upstream ref short name, e.g. "origin/main". Nil when no upstream
        /// has been configured for this branch.
        public let upstream: String?
        /// Commits the local branch is ahead of the upstream by. Zero when no
        /// upstream is configured.
        public let ahead: Int
        /// Commits the local branch is behind the upstream by.
        public let behind: Int
        /// Configured remotes (e.g. ["origin"]).
        public let remotes: [String]
    }

    /// Inspects the current branch's relationship to its tracked upstream and
    /// the configured remotes. Returns nil when the repository can't be read.
    public static func upstreamStatus(at repoPath: String) async -> UpstreamStatus? {
        try? await readUpstreamStatus(at: repoPath)
    }

    /// A detached HEAD has no upstream status. A failure to read HEAD is an error.
    public static func readUpstreamStatus(at repoPath: String) async throws -> UpstreamStatus? {
        guard let branch = try await readBranch(at: repoPath) else { return nil }

        let upstreamRaw = await run(
            ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
            at: repoPath, timeout: 5
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        let upstream = (upstreamRaw?.isEmpty == false) ? upstreamRaw : nil

        var ahead = 0
        var behind = 0
        if upstream != nil,
           let counts = await run(
               ["rev-list", "--left-right", "--count", "@{u}...HEAD"],
               at: repoPath, timeout: 15
           )?.trimmingCharacters(in: .whitespacesAndNewlines)
        {
            let parts = counts.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if parts.count >= 2 {
                behind = Int(parts[0]) ?? 0
                ahead = Int(parts[1]) ?? 0
            }
        }

        let remotesRaw = await run(["remote"], at: repoPath, timeout: 5) ?? ""
        let remotes = remotesRaw
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return UpstreamStatus(
            branch: branch,
            upstream: upstream,
            ahead: ahead,
            behind: behind,
            remotes: remotes
        )
    }

    /// Pushes the current branch. When `setUpstream` is true (or no upstream is
    /// configured), runs `git push -u <remote> <branch>` to create and track a
    /// new remote branch. Returns nil on success or the combined output on
    /// failure.
    public static func push(
        at repoPath: String,
        remote: String = "origin",
        branch: String,
        setUpstream: Bool
    ) async -> String? {
        var args = ["push"]
        if setUpstream {
            args.append("-u")
            args.append(remote)
            args.append(branch)
        }
        return await runWithError(args, at: repoPath)
    }

    /// Lists main and master first, followed by other branches in most-recent-commit order.
    public static func listLocalBranches(at path: String) async -> [String] {
        guard let result = await run(
            ["for-each-ref", "--sort=-committerdate", "--format=%(refname:lstrip=2)", "refs/heads/"],
            at: path
        ) else {
            return []
        }
        return GitBranchOrder.primaryFirst(result.split(separator: "\n").map(String.init), by: \.self)
    }

    // MARK: - Uncommitted changes

    /// Which side of the working tree an uncommitted change lives on.
    public enum GitChangeKind: Sendable {
        case staged
        case unstaged
        case untracked
    }

    /// One uncommitted file in the working tree, with its unified diff.
    public struct GitChange: Sendable {
        public let displayPath: String
        public let statusChar: String
        public let kind: GitChangeKind
        public let unifiedDiff: String
        public let truncated: Bool
    }

    /// Maximum number of diff lines kept per file before truncation.
    private static let maxDiffLines = 800

    /// Returns every uncommitted change in the working tree at `repoPath`:
    /// staged, unstaged, and untracked files, each with its unified diff. A
    /// file modified both in the index and the worktree yields two entries
    /// (one `.staged`, one `.unstaged`). Returns nil when `repoPath` is not a
    /// git repository.
    public static func uncommittedChanges(at repoPath: String) async -> [GitChange]? {
        guard let statusRaw = await run(
            ["--no-optional-locks", "status", "--porcelain=v1", "-z"],
            at: repoPath
        ) else {
            return nil
        }

        var changes: [GitChange] = []
        // Porcelain `-z` records are NUL-terminated; renames/copies append a
        // second NUL-terminated token for the original path.
        let tokens = statusRaw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i < tokens.count {
            let entry = tokens[i]
            i += 1
            guard entry.count >= 3 else { continue }
            let chars = Array(entry)
            let indexChar = chars[0]    // staged side
            let worktreeChar = chars[1] // worktree side
            let displayPath = String(entry.dropFirst(3))

            let isUntracked = (indexChar == "?" && worktreeChar == "?")
            let isRename = indexChar == "R" || worktreeChar == "R"
            if isRename, i < tokens.count {
                i += 1 // skip the rename's original-path token
            }

            if isUntracked {
                let diff = await untrackedDiff(displayPath: displayPath, repoPath: repoPath)
                changes.append(GitChange(
                    displayPath: displayPath,
                    statusChar: "?",
                    kind: .untracked,
                    unifiedDiff: diff.text,
                    truncated: diff.truncated
                ))
            } else if worktreeChar != " " {
                let raw = await run(["diff", "--no-color", "--", displayPath], at: repoPath) ?? ""
                let clipped = clipDiff(raw)
                changes.append(GitChange(
                    displayPath: displayPath,
                    statusChar: String(worktreeChar),
                    kind: .unstaged,
                    unifiedDiff: clipped.text,
                    truncated: clipped.truncated
                ))
            }

            if !isUntracked, indexChar != " " {
                let raw = await run(["diff", "--cached", "--no-color", "--", displayPath], at: repoPath) ?? ""
                let clipped = clipDiff(raw)
                changes.append(GitChange(
                    displayPath: displayPath,
                    statusChar: String(indexChar),
                    kind: .staged,
                    unifiedDiff: clipped.text,
                    truncated: clipped.truncated
                ))
            }
        }
        return changes
    }

    /// Builds an all-added pseudo-diff for an untracked file by reading its
    /// contents. Binary or unreadable files yield an empty diff.
    private static func untrackedDiff(
        displayPath: String,
        repoPath: String
    ) async -> (text: String, truncated: Bool) {
        let absolute = (repoPath as NSString).appendingPathComponent(displayPath)
        guard let content = try? String(contentsOf: URL(fileURLWithPath: absolute), encoding: .utf8) else {
            return ("", false)
        }
        let lines = content.components(separatedBy: "\n")
        let capped = lines.count > maxDiffLines
        let kept = capped ? Array(lines.prefix(maxDiffLines)) : lines
        return (kept.map { "+" + $0 }.joined(separator: "\n"), capped)
    }

    /// Clips a unified diff to `maxDiffLines` lines.
    private static func clipDiff(_ diff: String) -> (text: String, truncated: Bool) {
        let lines = diff.components(separatedBy: "\n")
        guard lines.count > maxDiffLines else { return (diff, false) }
        return (lines.prefix(maxDiffLines).joined(separator: "\n"), true)
    }
}

#endif
