import CryptoKit
import Darwin
import Foundation
import RxCodeCore

nonisolated enum WebDesignToolchain {
    struct Resolved: Sendable {
        let bunPath: String
        let bunVersion: String

        var environment: [String: String] {
            var environment = ProcessInfo.processInfo.environment
            let binDirectory = URL(fileURLWithPath: bunPath).deletingLastPathComponent().path
            environment["PATH"] = "\(binDirectory):\(environment["PATH"] ?? "/usr/bin:/bin")"
            environment["NEXT_TELEMETRY_DISABLED"] = "1"
            return environment
        }
    }

    /// Tests can simulate a failed runtime preflight without consulting the network.
    nonisolated(unsafe) static var testOverridePath: String?

    static func discover(
        onStage: @Sendable (String) async -> Void = { _ in }
    ) async throws -> Resolved {
        await onStage(String(localized: "Checking Bun…"))
        if let override = testOverridePath ?? ProcessInfo.processInfo.environment["RXCODE_WEB_DESIGN_BUN_OVERRIDE"] {
            let binary = URL(fileURLWithPath: override, isDirectory: true).appending(path: "bun")
            guard let runtime = await locate(binary) else {
                try Task.checkCancellation()
                throw WebDesignBuildError(stage: .runtimeDiscovery, message: "The selected Bun runtime is unavailable.")
            }
            return runtime
        }

        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        let bunHome = ProcessInfo.processInfo.environment["BUN_INSTALL"].map { URL(fileURLWithPath: $0) }
            ?? home.appending(path: ".bun")
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = [BunComponentInstaller.directory, bunHome.appending(path: "bin")]
            + path.split(separator: ":").filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: String($0)) }
            + [URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")]
        var seen = Set<String>()
        for directory in directories where seen.insert(directory.standardizedFileURL.path).inserted {
            try Task.checkCancellation()
            if let runtime = await locate(directory.appending(path: "bun")) { return runtime }
        }

        try Task.checkCancellation()
        await onStage(String(localized: "Downloading and installing Bun…"))
        do {
            let runtime = try await BunComponentInstaller.shared.install()
            try Task.checkCancellation()
            return runtime
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WebDesignBuildError(stage: .runtimeDiscovery, message: "Could not install Bun: \(error.localizedDescription)")
        }
    }

    fileprivate static func locate(_ binary: URL) async -> Resolved? {
        guard FileManager.default.isExecutableFile(atPath: binary.path),
              let result = try? await WebDesignProcess.run(
                executable: binary.path, arguments: ["--version"], cwd: FileManager.default.temporaryDirectory,
                environment: ProcessInfo.processInfo.environment, timeout: .seconds(5)
              ), result.exitCode == 0 else { return nil }
        let version = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = version.wholeMatch(of: /(\d+)\.(\d+)\.\d+/),
              let major = Int(match.1), let minor = Int(match.2),
              major > 1 || (major == 1 && minor >= 4) else { return nil }
        return Resolved(bunPath: binary.path, bunVersion: version)
    }
}

/// Keeps the downloaded runtime in Application Support and shares one install across studio windows.
private actor BunComponentInstaller {
    static let shared = BunComponentInstaller()
    nonisolated private static let version = "1.4.5"
    nonisolated static var directory: URL {
        AppSupport.bundleScopedURL.appending(path: "Components/Bun/\(version)", directoryHint: .isDirectory)
    }

    private var installation: Task<WebDesignToolchain.Resolved, Error>?

    func install() async throws -> WebDesignToolchain.Resolved {
        if let installation { return try await installation.value }
        let task = Task { try await Self.download() }
        installation = task
        defer { installation = nil }
        return try await task.value
    }

    nonisolated private static func download() async throws -> WebDesignToolchain.Resolved {
        let destination = directory.appending(path: "bun")
        if let installed = await WebDesignToolchain.locate(destination) { return installed }

        // Match the archive digests published with the pinned official release.
        #if arch(arm64)
        let asset = "bun-darwin-aarch64"
        let checksum = "b5d6bc2e13caf14e57c89661e89efd073ff16165b41bfe43882616410609cd10"
        #else
        let asset = "bun-darwin-x64-baseline"
        let checksum = "fb0121739a7e80e7511b6bfe4d2116422b48ba18a013acadef0c425348e95891"
        #endif
        let url = URL(string: "https://github.com/oven-sh/bun/releases/download/bun-v\(version)/\(asset).zip")!

        return try await DownloadCenter.track("Bun \(version)", kind: .component) { item in
            let files = FileManager.default
            let staging = directory.appending(path: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: staging) }

            let archive = staging.appending(path: "bun.zip")
            _ = try await LocalModelDownloader().download(url, to: archive) { received, total in
                DownloadCenter.update(item, phase: .downloading, receivedBytes: received, totalBytes: total)
            }
            await MainActor.run { DownloadCenter.shared.update(item, phase: .installing) }
            try Task.checkCancellation()

            let archiveData = try Data(contentsOf: archive, options: .mappedIfSafe)
            let digest = SHA256.hash(data: archiveData).map { String(format: "%02x", $0) }.joined()
            guard digest == checksum else {
                throw DesignFormatError("The Bun download failed checksum verification.")
            }

            let output = try await WebDesignProcess.run(
                executable: "/usr/bin/ditto", arguments: ["-x", "-k", archive.path, staging.path],
                cwd: staging, environment: ProcessInfo.processInfo.environment, timeout: .seconds(30)
            )
            guard output.exitCode == 0 else {
                throw DesignFormatError("Could not unpack the Bun archive: \(output.combinedOutput)")
            }
            let binary = staging.appending(path: asset).appending(path: "bun")
            let extracted = await WebDesignToolchain.locate(binary)
            try Task.checkCancellation()
            guard extracted?.bunVersion == version else {
                throw DesignFormatError("The extracted Bun executable failed its version check.")
            }
            // Both paths are on the same volume. Publish the verified executable atomically.
            guard rename(binary.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return WebDesignToolchain.Resolved(bunPath: destination.path, bunVersion: version)
        }
    }
}
