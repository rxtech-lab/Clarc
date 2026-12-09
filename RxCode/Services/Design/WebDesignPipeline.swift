import CryptoKit
import Foundation
import RxCodeCore

nonisolated struct WebDesignBuildError: LocalizedError, Sendable {
    let stage: WebDesignBuildStage
    let message: String

    var errorDescription: String? {
        "\(stage.rawValue) failed: \(message)"
    }
}

nonisolated struct WebDesignCandidatePayload: Codable, Equatable, Sendable {
    struct FileEntry: Codable, Equatable, Sendable {
        let path: String
        let content: String
    }

    static let replyByteLimit = 512 * 1024
    static let fence = "```rxwebdesign"
    static let endFence = "```"

    struct ImageAsset: Codable, Equatable, Sendable {
        let path: String
        var projectPath: String?
        var prompt: String?
    }

    var images: [ImageAsset]?
    var title: String
    var entryRoute: String
    var routes: [WebDesignRoute]
    var files: [FileEntry]
    var deletedFiles: [String]?
    var reply: String?

    func validate() throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesignFormatError("Provide a non-empty website title.")
        }
        guard !routes.isEmpty else {
            throw DesignFormatError("Provide at least one named route.")
        }
        let normalizedEntry = WebDesignRoute.normalizePath(entryRoute)
        var seenPaths = Set<String>()
        for route in routes {
            guard !route.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DesignFormatError("Every route must have a non-empty name.")
            }
            guard seenPaths.insert(route.path).inserted else {
                throw DesignFormatError("Duplicate route path '\(route.path)'.")
            }
        }
        guard seenPaths.contains(normalizedEntry) else {
            throw DesignFormatError("Entry route '\(normalizedEntry)' must appear in routes.")
        }
        for file in files {
            _ = try WebDesignFingerprints.sanitizeEditableRelativePath(file.path)
        }
        var occupied = Set(files.map(\.path) + (deletedFiles ?? []))
        for image in images ?? [] {
            let path = try WebDesignFingerprints.sanitizeEditableRelativePath(image.path)
            let hasPrompt = !(image.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let ext = (path as NSString).pathExtension.lowercased()
            guard path == image.path, path.hasPrefix("public/"), occupied.insert(path).inserted,
                  (image.projectPath != nil) != hasPrompt,
                  image.projectPath.map({ ($0 as NSString).pathExtension.lowercased() == ext }) ?? (ext == "png") else {
                throw DesignFormatError("Provide a unique public image path and either a matching project image or a generation prompt for a PNG.")
            }
        }
        for deleted in deletedFiles ?? [] {
            _ = try WebDesignFingerprints.sanitizeEditableRelativePath(deleted)
        }
    }

    static func checkStreamingSize(_ text: String) throws {
        if text.utf8.count > replyByteLimit + 64 {
            throw DesignFormatError("Web design response exceeds \(replyByteLimit / 1024) KB limit.")
        }
    }

    static func decode(from reply: String) throws -> Self {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
        guard trimmed.utf8.count <= replyByteLimit + 64 else {
            throw DesignFormatError("Web design response exceeds \(replyByteLimit / 1024) KB limit.")
        }
        guard let startRange = trimmed.range(of: fence + "\n") else {
            throw DesignFormatError("Return exactly one fenced rxwebdesign JSON block.")
        }
        let afterStart = trimmed[startRange.upperBound...]
        guard let endRange = afterStart.range(of: "\n" + endFence, options: .backwards) else {
            throw DesignFormatError("Return exactly one fenced rxwebdesign JSON block.")
        }
        let prefix = trimmed[..<startRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = afterStart[endRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard prefix.isEmpty, suffix.isEmpty else {
            throw DesignFormatError("Return only one fenced rxwebdesign JSON block with no surrounding text.")
        }
        let jsonString = String(afterStart[..<endRange.lowerBound])
        let data = Data(jsonString.utf8)
        do {
            let decoded = try JSONDecoder().decode(Self.self, from: data)
            try decoded.validate()
            return decoded
        } catch let error as DesignFormatError {
            throw error
        } catch let DecodingError.keyNotFound(key, context) {
            throw DesignFormatError("Missing '\(key.stringValue)' at \(context.codingPath.map(\.stringValue).joined(separator: ".")).")
        } catch let DecodingError.typeMismatch(_, context) {
            throw DesignFormatError("\(context.codingPath.map(\.stringValue).joined(separator: ".")): \(context.debugDescription)")
        } catch {
            throw DesignFormatError("Invalid rxwebdesign JSON: \(error.localizedDescription)")
        }
    }
}

nonisolated enum WebDesignStorage {
    static func rootURL(baseURL: URL) -> URL {
        baseURL.appending(path: "WebDesigns", directoryHint: .isDirectory)
    }

    static func publishedRoot(baseURL: URL) -> URL {
        rootURL(baseURL: baseURL).appending(path: "Published", directoryHint: .isDirectory)
    }

    static func publishedVersionDirectory(baseURL: URL, planID: UUID, versionID: UUID) -> URL {
        publishedRoot(baseURL: baseURL)
            .appending(path: planID.uuidString, directoryHint: .isDirectory)
            .appending(path: versionID.uuidString, directoryHint: .isDirectory)
    }

    static func candidatesRoot(baseURL: URL) -> URL {
        rootURL(baseURL: baseURL).appending(path: "Candidates", directoryHint: .isDirectory)
    }

    static func previewsRoot(baseURL: URL) -> URL {
        rootURL(baseURL: baseURL).appending(path: "Previews", directoryHint: .isDirectory)
    }

    /// Remove abandoned temporary candidate/preview/staging directories left by previous runs.
    static func recoverAbandonedTemporaryDirectories(baseURL: URL) {
        let fm = FileManager.default
        for tempRoot in [candidatesRoot(baseURL: baseURL), previewsRoot(baseURL: baseURL)] {
            guard let items = try? fm.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: nil) else { continue }
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
        let published = publishedRoot(baseURL: baseURL)
        if let planDirs = try? fm.contentsOfDirectory(at: published, includingPropertiesForKeys: nil) {
            for planDir in planDirs {
                guard let entries = try? fm.contentsOfDirectory(at: planDir, includingPropertiesForKeys: nil) else { continue }
                for entry in entries where entry.lastPathComponent.hasPrefix(".staging-") {
                    try? fm.removeItem(at: entry)
                }
            }
        }
    }

    /// Delete the permanent directory for a Web design version once no planning or implementation thread retains it.
    static func deleteVersionArtifacts(sourceFolderPath: String) {
        let fm = FileManager.default
        let sourceURL = URL(fileURLWithPath: sourceFolderPath, isDirectory: true).standardizedFileURL
        let versionDir = sourceURL.lastPathComponent == "source" ? sourceURL.deletingLastPathComponent() : sourceURL
        if fm.fileExists(atPath: versionDir.path) {
            try? fm.removeItem(at: versionDir)
        }
        let planDir = versionDir.deletingLastPathComponent()
        if let remaining = try? fm.contentsOfDirectory(atPath: planDir.path), remaining.isEmpty {
            try? fm.removeItem(at: planDir)
        }
    }
}

nonisolated enum WebDesignTemplate {
    static let starterTitle = "Untitled Web Design"
    static let starterEntryRoute = "/"
    static let starterRoutes: [WebDesignRoute] = [WebDesignRoute(name: "Home", path: "/")]

    static func resolveDirectory() throws -> URL {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let bundled = Bundle.main.url(forResource: "WebDesignStarter", withExtension: nil) {
            candidates.append(bundled)
        }
        if let resourceRoot = Bundle.main.resourceURL {
            candidates.append(resourceRoot.appending(path: "WebDesignStarter", directoryHint: .isDirectory))
        }
        let sourceFallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Design
            .deletingLastPathComponent() // Services
            .deletingLastPathComponent() // RxCode
            .appending(path: "Resources/WebDesignStarter", directoryHint: .isDirectory)
        candidates.append(sourceFallback)

        for candidate in candidates {
            let pkg = candidate.appending(path: "package.json")
            let lock = candidate.appending(path: "package-lock.json")
            if fm.fileExists(atPath: pkg.path), fm.fileExists(atPath: lock.path) {
                return candidate
            }
        }
        throw WebDesignBuildError(stage: .runtimeDiscovery, message: "Bundled Next.js starter template was not found.")
    }

    static func supportedNodeRange(in templateDir: URL) -> String {
        let pkgURL = templateDir.appending(path: "package.json")
        guard let data = try? Data(contentsOf: pkgURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let engines = object["engines"] as? [String: Any],
              let range = engines["node"] as? String,
              !range.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ">=18.18.0 <25.0.0"
        }
        return range
    }
}

nonisolated struct WebDesignToolchain: Sendable {
    struct Resolved: Equatable, Sendable {
        let nodePath: String
        let npmPath: String
        let binDirectory: String
        let nodeVersion: String
        let npmVersion: String
    }

    struct Semver: Comparable, Equatable, Sendable {
        let major: Int
        let minor: Int
        let patch: Int

        init?(_ raw: String) {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "^v", with: "", options: .regularExpression)
                .split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            let parts = cleaned.split(separator: ".").compactMap { Int($0) }
            guard !parts.isEmpty else { return nil }
            major = parts[0]
            minor = parts.count > 1 ? parts[1] : 0
            patch = parts.count > 2 ? parts[2] : 0
        }

        static func < (lhs: Semver, rhs: Semver) -> Bool {
            if lhs.major != rhs.major { return lhs.major < rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
            return lhs.patch < rhs.patch
        }
    }

    static let overrideEnvironmentKey = "RXCODE_WEB_DESIGN_NODE_OVERRIDE"
    static let unavailableSentinel = "unavailable"

    /// Optional runtime override for deterministic unit/UI tests (e.g., simulating missing Node.js).
    nonisolated(unsafe) static var testOverridePath: String? = nil

    static func satisfies(version: Semver, range: String) -> Bool {
        let tokens = range.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return true }
        for token in tokens {
            if token.hasPrefix(">="), let target = Semver(String(token.dropFirst(2))) {
                if !(version >= target) { return false }
            } else if token.hasPrefix("<="), let target = Semver(String(token.dropFirst(2))) {
                if !(version <= target) { return false }
            } else if token.hasPrefix(">"), let target = Semver(String(token.dropFirst(1))) {
                if !(version > target) { return false }
            } else if token.hasPrefix("<"), let target = Semver(String(token.dropFirst(1))) {
                if !(version < target) { return false }
            } else if token.hasPrefix("="), let target = Semver(String(token.dropFirst(1))) {
                if version != target { return false }
            } else if let target = Semver(token) {
                if version != target { return false }
            }
        }
        return true
    }

    static func discover(requiredNodeRange: String) async throws -> Resolved {
        let fm = FileManager.default
        let overrideValue = testOverridePath ?? ProcessInfo.processInfo.environment[overrideEnvironmentKey]
        if let overrideValue {
            let trimmed = overrideValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == unavailableSentinel {
                throw WebDesignBuildError(
                    stage: .runtimeDiscovery,
                    message: "Node.js and npm are unavailable. Install Node.js (\(requiredNodeRange)) and select Retry."
                )
            }
            let dir = URL(fileURLWithPath: trimmed, isDirectory: true)
            let node = dir.appending(path: "node").path
            let npm = dir.appending(path: "npm").path
            guard fm.isExecutableFile(atPath: node), fm.isExecutableFile(atPath: npm) else {
                throw WebDesignBuildError(
                    stage: .runtimeDiscovery,
                    message: "Node.js or npm could not be found in \(trimmed). Install Node.js (\(requiredNodeRange)) and select Retry."
                )
            }
            return try await verifyBinaries(nodePath: node, npmPath: npm, binDirectory: dir.path, requiredNodeRange: requiredNodeRange)
        }

        var searchDirs: [String] = []
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            searchDirs.append(contentsOf: envPath.split(separator: ":").map(String.init))
        }
        let home = fm.homeDirectoryForCurrentUser.path
        searchDirs.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.volta/bin",
            "\(home)/.asdf/shims",
            "\(home)/.mise/shims",
            "\(home)/.fnm/current/bin",
        ])

        // Prefer highest installed nvm node version if present.
        let nvmRoot = URL(fileURLWithPath: "\(home)/.nvm/versions/node", isDirectory: true)
        if let versions = try? fm.contentsOfDirectory(at: nvmRoot, includingPropertiesForKeys: nil) {
            let sorted = versions.sorted { lhs, rhs in
                let lv = Semver(lhs.lastPathComponent) ?? Semver("0.0.0")!
                let rv = Semver(rhs.lastPathComponent) ?? Semver("0.0.0")!
                return lv > rv
            }
            for dir in sorted {
                searchDirs.append(dir.appending(path: "bin").path)
            }
        }

        var seen = Set<String>()
        var firstFailure: Error?
        for dir in searchDirs where !dir.isEmpty && seen.insert(dir).inserted {
            let node = (dir as NSString).appendingPathComponent("node")
            let npm = (dir as NSString).appendingPathComponent("npm")
            if fm.isExecutableFile(atPath: node), fm.isExecutableFile(atPath: npm) {
                do {
                    return try await verifyBinaries(nodePath: node, npmPath: npm, binDirectory: dir, requiredNodeRange: requiredNodeRange)
                } catch {
                    if firstFailure == nil { firstFailure = error }
                }
            }
        }

        // Login shell fallback in case the user manages Node via shell profile.
        if let shellResult = try? await WebDesignProcess.run(
            executable: "/bin/zsh",
            arguments: ["-lc", "command -v node && command -v npm"],
            cwd: URL(fileURLWithPath: "/tmp"),
            environment: ProcessInfo.processInfo.environment,
            timeout: .seconds(10)
        ), shellResult.exitCode == 0 {
            let lines = shellResult.stdout.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if lines.count >= 2, fm.isExecutableFile(atPath: lines[0]), fm.isExecutableFile(atPath: lines[1]) {
                let binDir = URL(fileURLWithPath: lines[0]).deletingLastPathComponent().path
                if seen.insert(binDir).inserted {
                    do {
                        return try await verifyBinaries(nodePath: lines[0], npmPath: lines[1], binDirectory: binDir, requiredNodeRange: requiredNodeRange)
                    } catch {
                        if firstFailure == nil { firstFailure = error }
                    }
                }
            }
        }

        if let firstFailure {
            throw firstFailure
        }

        throw WebDesignBuildError(
            stage: .runtimeDiscovery,
            message: "Node.js and npm were not found. Install Node.js (\(requiredNodeRange)) and select Retry."
        )
    }

    private static func verifyBinaries(
        nodePath: String,
        npmPath: String,
        binDirectory: String,
        requiredNodeRange: String
    ) async throws -> Resolved {
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "\(binDirectory):\(existingPath)"

        let nodeOut: WebDesignProcess.Output
        do {
            nodeOut = try await WebDesignProcess.run(
                executable: nodePath,
                arguments: ["-v"],
                cwd: URL(fileURLWithPath: "/tmp"),
                environment: env,
                timeout: .seconds(10)
            )
        } catch {
            throw WebDesignBuildError(stage: .runtimeDiscovery, message: "Could not execute Node.js: \(error.localizedDescription)")
        }
        guard nodeOut.exitCode == 0 else {
            throw WebDesignBuildError(stage: .runtimeDiscovery, message: "Node.js failed version check: \(nodeOut.combinedOutput)")
        }
        let nodeVersionString = nodeOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let nodeSemver = Semver(nodeVersionString) else {
            throw WebDesignBuildError(stage: .runtimeDiscovery, message: "Could not parse Node.js version '\(nodeVersionString)'.")
        }
        guard satisfies(version: nodeSemver, range: requiredNodeRange) else {
            throw WebDesignBuildError(
                stage: .runtimeDiscovery,
                message: "Node.js \(nodeVersionString) is outside the supported template range (\(requiredNodeRange))."
            )
        }

        let npmOut: WebDesignProcess.Output
        do {
            npmOut = try await WebDesignProcess.run(
                executable: npmPath,
                arguments: ["-v"],
                cwd: URL(fileURLWithPath: "/tmp"),
                environment: env,
                timeout: .seconds(10)
            )
        } catch {
            throw WebDesignBuildError(stage: .runtimeDiscovery, message: "Could not execute npm: \(error.localizedDescription)")
        }
        guard npmOut.exitCode == 0 else {
            throw WebDesignBuildError(stage: .runtimeDiscovery, message: "npm failed version check: \(npmOut.combinedOutput)")
        }
        let npmVersionString = npmOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return Resolved(
            nodePath: nodePath,
            npmPath: npmPath,
            binDirectory: binDirectory,
            nodeVersion: nodeVersionString,
            npmVersion: npmVersionString
        )
    }
}

nonisolated enum WebDesignFingerprints {
    static let excludedDirectoryNames: Set<String> = ["node_modules", ".next", ".git", ".turbo", "out"]
    static let excludedFileNames: Set<String> = [".DS_Store", "tsconfig.tsbuildinfo"]
    static let protectedRootFiles: Set<String> = [
        "package.json",
        "package-lock.json",
        "next.config.ts",
        "next.config.mjs",
        "next.config.js",
        "tsconfig.json",
        "postcss.config.mjs",
        "postcss.config.js",
        "tailwind.config.ts",
        "tailwind.config.js",
        "next-env.d.ts",
    ]
    static let allowedEditablePrefixes: [String] = ["src/", "public/"]

    static func sanitizeEditableRelativePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\0"),
              !trimmed.contains("\\") else {
            throw DesignFormatError("Invalid file path '\(raw)'.")
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !parts.contains(""), !parts.contains("."), !parts.contains("..") else {
            throw DesignFormatError("File path '\(raw)' escapes the candidate directory.")
        }
        if let first = parts.first, excludedDirectoryNames.contains(first) || protectedRootFiles.contains(trimmed) {
            throw DesignFormatError("File path '\(raw)' is managed by the template and cannot be overwritten.")
        }
        guard allowedEditablePrefixes.contains(where: { trimmed.hasPrefix($0) }) else {
            throw DesignFormatError("Generated file '\(raw)' must stay inside src/ or public/.")
        }
        return parts.joined(separator: "/")
    }

    static func resolveFileURL(relativePath: String, inside root: URL) throws -> URL {
        let safe = try sanitizeEditableRelativePath(relativePath)
        let standardizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let target = standardizedRoot.appending(path: safe).standardizedFileURL
        guard target.path.hasPrefix(standardizedRoot.path + "/") else {
            throw DesignFormatError("File path '\(relativePath)' escapes candidate directory.")
        }
        return target
    }

    /// Copy only immutable source files, excluding installed dependencies and build output.
    static func copyCleanSource(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let standardizedSource = source.standardizedFileURL.resolvingSymlinksInPath()
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        guard let enumerator = fm.enumerator(
            at: standardizedSource,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
            options: []
        ) else {
            throw WebDesignBuildError(stage: .publishing, message: "Could not enumerate source directory \(source.path).")
        }
        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            let name = itemURL.lastPathComponent
            if values.isDirectory == true {
                if excludedDirectoryNames.contains(name) {
                    enumerator.skipDescendants()
                    continue
                }
                let relative = relativePath(of: itemURL, from: standardizedSource)
                try fm.createDirectory(at: destination.appending(path: relative, directoryHint: .isDirectory), withIntermediateDirectories: true)
                continue
            }
            if excludedFileNames.contains(name) { continue }
            if values.isSymbolicLink == true {
                throw WebDesignBuildError(stage: .publishing, message: "Symlinks are not permitted in Web design sources (\(name)).")
            }
            guard values.isRegularFile == true else { continue }
            let relative = relativePath(of: itemURL, from: standardizedSource)
            let destFile = destination.appending(path: relative)
            try fm.createDirectory(at: destFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destFile.path) {
                try fm.removeItem(at: destFile)
            }
            try fm.copyItem(at: itemURL, to: destFile)
        }
    }

    /// Compute SHA-256 hex digest for every source file under `sourceDirectory`.
    static func compute(in sourceDirectory: URL) throws -> [String: String] {
        let fm = FileManager.default
        let standardizedRoot = sourceDirectory.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: standardizedRoot.path, isDirectory: &isDir), isDir.boolValue else {
            throw DesignFormatError("Web design source directory is missing at \(sourceDirectory.path).")
        }
        guard let enumerator = fm.enumerator(
            at: standardizedRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw DesignFormatError("Unable to inspect Web design source directory.")
        }
        var fingerprints: [String: String] = [:]
        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            let name = itemURL.lastPathComponent
            if values.isDirectory == true {
                if excludedDirectoryNames.contains(name) {
                    throw DesignFormatError("Immutable Web design source unexpectedly contains '\(name)'.")
                }
                continue
            }
            if excludedFileNames.contains(name) { continue }
            if values.isSymbolicLink == true {
                throw DesignFormatError("Immutable Web design source contains a disallowed symlink '\(name)'.")
            }
            guard values.isRegularFile == true else { continue }
            let rel = relativePath(of: itemURL, from: standardizedRoot)
            let data = try Data(contentsOf: itemURL)
            let digest = SHA256.hash(data: data)
            fingerprints[rel] = digest.map { String(format: "%02x", $0) }.joined()
        }
        return fingerprints
    }

    static func verify(expected: [String: String], in sourceDirectory: URL, versionNumber: Int) throws {
        let actual = try compute(in: sourceDirectory)
        for (path, expectedDigest) in expected.sorted(by: { $0.key < $1.key }) {
            guard let actualDigest = actual[path] else {
                throw DesignFormatError("Approved Web design v\(versionNumber) failed verification: missing file '\(path)'.")
            }
            guard actualDigest == expectedDigest else {
                throw DesignFormatError("Approved Web design v\(versionNumber) failed verification: '\(path)' does not match its recorded fingerprint.")
            }
        }
        for extraPath in actual.keys.sorted() where expected[extraPath] == nil {
            throw DesignFormatError("Approved Web design v\(versionNumber) failed verification: unexpected file '\(extraPath)'.")
        }
    }

    static func parseLockedDependencies(in sourceDirectory: URL) -> [String: String] {
        var declaredNames: [String] = []
        var fallbackVersions: [String: String] = [:]
        if let pkgData = try? Data(contentsOf: sourceDirectory.appending(path: "package.json")),
           let pkg = try? JSONSerialization.jsonObject(with: pkgData) as? [String: Any] {
            for key in ["dependencies", "devDependencies"] {
                if let map = pkg[key] as? [String: String] {
                    for (name, ver) in map {
                        declaredNames.append(name)
                        fallbackVersions[name] = ver
                    }
                }
            }
        }
        var resolved: [String: String] = [:]
        if let lockData = try? Data(contentsOf: sourceDirectory.appending(path: "package-lock.json")),
           let lock = try? JSONSerialization.jsonObject(with: lockData) as? [String: Any] {
            if let packages = lock["packages"] as? [String: Any] {
                for name in declaredNames {
                    if let entry = packages["node_modules/\(name)"] as? [String: Any],
                       let version = entry["version"] as? String {
                        resolved[name] = version
                    }
                }
            }
            if let deps = lock["dependencies"] as? [String: Any] {
                for name in declaredNames where resolved[name] == nil {
                    if let entry = deps[name] as? [String: Any],
                       let version = entry["version"] as? String {
                        resolved[name] = version
                    }
                }
            }
        }
        for name in declaredNames where resolved[name] == nil {
            if let fallback = fallbackVersions[name] {
                resolved[name] = fallback
            }
        }
        return resolved
    }

    /// Static fallback scan of `data-rxcode-id="..."` in `src/` files so multi-page element IDs are preserved even when not visited.
    static func scanSourceElementIDs(in sourceDirectory: URL) -> [String] {
        let srcDir = sourceDirectory.appending(path: "src", directoryHint: .isDirectory)
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: srcDir, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var ids: [String] = []
        var seen = Set<String>()
        let regex = #/data-rxcode-id=["']([A-Za-z0-9._:-]+)["']/#
        for case let fileURL as URL in enumerator {
            guard ["tsx", "ts", "jsx", "js"].contains(fileURL.pathExtension.lowercased()),
                  let text = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
            for match in text.matches(of: regex) {
                let id = String(match.1)
                if seen.insert(id).inserted { ids.append(id) }
            }
        }
        return ids
    }

    private static func relativePath(of url: URL, from root: URL) -> String {
        let full = url.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        if full.hasPrefix(prefix) {
            return String(full.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }
}
