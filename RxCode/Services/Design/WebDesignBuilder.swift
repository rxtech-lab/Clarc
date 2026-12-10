import Foundation
import RxCodeCore

nonisolated struct WebDesignBuiltCandidate: @unchecked Sendable {
    let server: WebDesignPreviewServer
    let workingDirectory: URL
    let title: String
    let entryRoute: String
    let routes: [WebDesignRoute]
    let verifiedBunVersion: String
    let dependencyVersions: [String: String]
    let reply: String?
}

/// Off-MainActor builder and route verifier for Web Design Studio candidates and reopened versions.
nonisolated enum WebDesignBuilder {
    static func buildStarterCandidate(
        baseURL: URL,
        title: String = WebDesignTemplate.starterTitle,
        onStage: @Sendable (String) async -> Void = { _ in }
    ) async throws -> WebDesignBuiltCandidate {
        let templateDir = try WebDesignTemplate.resolveDirectory()
        let toolchain = try await WebDesignToolchain.discover(onStage: onStage)

        let candidateDir = WebDesignStorage.candidatesRoot(baseURL: baseURL)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try WebDesignFingerprints.copyCleanSource(from: templateDir, to: candidateDir)
            return try await installBuildAndVerify(
                workingDirectory: candidateDir,
                toolchain: toolchain,
                title: title,
                entryRoute: WebDesignTemplate.starterEntryRoute,
                routes: WebDesignTemplate.starterRoutes,
                reply: nil,
                onStage: onStage
            )
        } catch {
            try? FileManager.default.removeItem(at: candidateDir)
            throw error
        }
    }

    static func buildAgentCandidate(
        baseURL: URL,
        baseSourceFolder: URL?,
        payload: WebDesignCandidatePayload,
        imageData: [String: Data] = [:],
        onStage: @Sendable (String) async -> Void = { _ in }
    ) async throws -> WebDesignBuiltCandidate {
        try payload.validate()
        let templateDir = try WebDesignTemplate.resolveDirectory()
        let toolchain = try await WebDesignToolchain.discover(onStage: onStage)

        let candidateDir = WebDesignStorage.candidatesRoot(baseURL: baseURL)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            let sourceToCopy = baseSourceFolder ?? templateDir
            try WebDesignFingerprints.copyCleanSource(from: sourceToCopy, to: candidateDir)
            try apply(payload: payload, to: candidateDir)
            for image in payload.images ?? [] {
                guard let data = imageData[image.path], !data.isEmpty else {
                    throw DesignFormatError("Missing image for \(image.path).")
                }
                let target = try WebDesignFingerprints.resolveFileURL(relativePath: image.path, inside: candidateDir)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
            }
            return try await installBuildAndVerify(
                workingDirectory: candidateDir,
                toolchain: toolchain,
                title: payload.title,
                entryRoute: WebDesignRoute.normalizePath(payload.entryRoute),
                routes: payload.routes,
                reply: payload.reply,
                onStage: onStage
            )
        } catch {
            try? FileManager.default.removeItem(at: candidateDir)
            throw error
        }
    }

    /// Rebuilds and starts an isolated preview server for an already published immutable Web version.
    static func preparePublishedPreview(
        baseURL: URL,
        metadata: WebDesignVersionMetadata,
        onStage: @Sendable (String) async -> Void = { _ in }
    ) async throws -> WebDesignBuiltCandidate {
        let sourceURL = URL(fileURLWithPath: metadata.sourceFolderPath, isDirectory: true)
        let toolchain = try await WebDesignToolchain.discover(onStage: onStage)

        let previewDir = WebDesignStorage.previewsRoot(baseURL: baseURL)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try WebDesignFingerprints.copyCleanSource(from: sourceURL, to: previewDir)
            return try await installBuildAndVerify(
                workingDirectory: previewDir,
                toolchain: toolchain,
                title: metadata.title,
                entryRoute: metadata.entryRoute,
                routes: metadata.routes,
                reply: nil,
                runTypecheck: false,
                // Published versions may contain pages intended to open after an in-site flow.
                requireDirectRoutes: false,
                onStage: onStage
            )
        } catch {
            try? FileManager.default.removeItem(at: previewDir)
            throw error
        }
    }

    static func publishImmutableVersion(
        baseURL: URL,
        planID: UUID,
        versionID: UUID,
        candidate: WebDesignBuiltCandidate,
        snapshotPNG: Data?,
        routeElementIDs: [String: [String]],
        elementLabels: [String: String]
    ) throws -> WebDesignVersionMetadata {
        let fm = FileManager.default
        let planDir = WebDesignStorage.publishedRoot(baseURL: baseURL).appending(path: planID.uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: planDir, withIntermediateDirectories: true)

        let stagingDir = planDir.appending(path: ".staging-\(versionID.uuidString)", directoryHint: .isDirectory)
        let finalDir = planDir.appending(path: versionID.uuidString, directoryHint: .isDirectory)
        if fm.fileExists(atPath: stagingDir.path) { try? fm.removeItem(at: stagingDir) }
        if fm.fileExists(atPath: finalDir.path) { try? fm.removeItem(at: finalDir) }

        do {
            let stagingSource = stagingDir.appending(path: "source", directoryHint: .isDirectory)
            try WebDesignFingerprints.copyCleanSource(from: candidate.workingDirectory, to: stagingSource)
            var finalSnapshotPath: String?
            if let snapshotPNG, !snapshotPNG.isEmpty {
                let stagingSnap = stagingDir.appending(path: "snapshot.png")
                try snapshotPNG.write(to: stagingSnap, options: .atomic)
                finalSnapshotPath = finalDir.appending(path: "snapshot.png").path
            }
            let fingerprints = try WebDesignFingerprints.compute(in: stagingSource)
            let deps = WebDesignFingerprints.parseLockedDependencies(in: stagingSource)
            try fm.moveItem(at: stagingDir, to: finalDir)
            let finalSource = finalDir.appending(path: "source", directoryHint: .isDirectory)
            return WebDesignVersionMetadata(
                title: candidate.title,
                entryRoute: candidate.entryRoute,
                routes: candidate.routes,
                sourceFolderPath: finalSource.path,
                snapshotPath: finalSnapshotPath,
                fileFingerprints: fingerprints,
                dependencyVersions: deps,
                verifiedBunVersion: candidate.verifiedBunVersion,
                routeElementIDs: routeElementIDs,
                elementLabels: elementLabels
            )
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    private static func apply(payload: WebDesignCandidatePayload, to candidateDir: URL) throws {
        let fm = FileManager.default
        for deleted in payload.deletedFiles ?? [] {
            let target = try WebDesignFingerprints.resolveFileURL(relativePath: deleted, inside: candidateDir)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
        }
        for entry in payload.files {
            let target = try WebDesignFingerprints.resolveFileURL(relativePath: entry.path, inside: candidateDir)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(entry.content.utf8).write(to: target, options: .atomic)
        }
    }

    private static func installBuildAndVerify(
        workingDirectory: URL,
        toolchain: WebDesignToolchain.Resolved,
        title: String,
        entryRoute: String,
        routes: [WebDesignRoute],
        reply: String?,
        runTypecheck: Bool = true,
        requireDirectRoutes: Bool = true,
        onStage: @Sendable (String) async -> Void
    ) async throws -> WebDesignBuiltCandidate {
        var env = toolchain.environment
        env["CI"] = "1"

        try Task.checkCancellation()
        await onStage("Installing locked dependencies…")
        // Bun imports the existing package-lock.json in memory and honors its pinned versions.
        let install = try await WebDesignProcess.run(
            executable: toolchain.bunPath,
            arguments: ["install", "--frozen-lockfile"],
            cwd: workingDirectory,
            environment: env,
            timeout: .seconds(240)
        )
        guard install.exitCode == 0 else {
            throw WebDesignBuildError(stage: .dependencyInstall, message: conciseError(install.combinedOutput, fallback: "Bun install exited with status \(install.exitCode)."))
        }

        if runTypecheck {
            try Task.checkCancellation()
            await onStage("Type-checking TypeScript…")
            let tc = try await WebDesignProcess.run(
                executable: toolchain.bunPath,
                arguments: ["--bun", "run", "typecheck"],
                cwd: workingDirectory,
                environment: env,
                timeout: .seconds(120)
            )
            guard tc.exitCode == 0 else {
                throw WebDesignBuildError(stage: .typecheck, message: conciseError(tc.combinedOutput, fallback: "TypeScript check exited with status \(tc.exitCode)."))
            }
        }

        try Task.checkCancellation()
        await onStage("Building Next.js site…")
        let build = try await WebDesignProcess.run(
            executable: toolchain.bunPath,
            arguments: ["--bun", "run", "build"],
            cwd: workingDirectory,
            environment: env,
            timeout: .seconds(240)
        )
        guard build.exitCode == 0 else {
            throw WebDesignBuildError(stage: .build, message: conciseError(build.combinedOutput, fallback: "Next.js build exited with status \(build.exitCode)."))
        }

        try Task.checkCancellation()
        await onStage("Starting preview server…")
        let server = try await WebDesignPreviewServer.start(
            workingDirectory: workingDirectory,
            toolchain: toolchain,
            entryRoute: entryRoute
        )

        do {
            try Task.checkCancellation()
            await onStage("Verifying routes…")
            try await verifyRoutes(routes, entryRoute: entryRoute, server: server, requireDirectRoutes: requireDirectRoutes)
        } catch {
            server.stop(removeWorkingDirectory: true)
            throw error
        }

        let deps = WebDesignFingerprints.parseLockedDependencies(in: workingDirectory)
        return WebDesignBuiltCandidate(
            server: server,
            workingDirectory: workingDirectory,
            title: title,
            entryRoute: entryRoute,
            routes: routes,
            verifiedBunVersion: toolchain.bunVersion,
            dependencyVersions: deps,
            reply: reply
        )
    }

    static func verifyRoutes(
        _ routes: [WebDesignRoute],
        entryRoute: String,
        server: WebDesignPreviewServer,
        requireDirectRoutes: Bool = true
    ) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = !requireDirectRoutes
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var pathsToCheck = [WebDesignRoute.normalizePath(entryRoute)]
        for route in routes where !pathsToCheck.contains(route.path) {
            pathsToCheck.append(route.path)
        }

        for path in pathsToCheck {
            try Task.checkCancellation()
            let url = server.url(for: path)
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(from: url)
            } catch {
                throw WebDesignBuildError(stage: .routeVerification, message: "Could not load route \(path): \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else {
                throw WebDesignBuildError(stage: .routeVerification, message: "Route \(path) did not return an HTTP response.")
            }
            if requireDirectRoutes, let destination = http.url,
               destination.scheme != url.scheme || destination.host != url.host || destination.port != url.port
                   || WebDesignRoute.normalizePath(destination.path) != WebDesignRoute.normalizePath(url.path) {
                let target = destination.host == url.host && destination.port == url.port ? destination.path : destination.absoluteString
                throw WebDesignBuildError(stage: .routeVerification, message: "Route \(path) redirects to \(target). Pages listed in Design Studio must open directly in a fresh preview session.")
            }
            guard (200..<300).contains(http.statusCode) else {
                throw WebDesignBuildError(stage: .routeVerification, message: "Route \(path) returned HTTP \(http.statusCode).")
            }
            let body = String(decoding: data, as: UTF8.self)
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw WebDesignBuildError(stage: .routeVerification, message: "Route \(path) returned an empty page.")
            }
            if body.contains("__next_error__") && (body.contains("NEXT_HTTP_ERROR_FALLBACK") || body.contains("Application error")) {
                throw WebDesignBuildError(stage: .routeVerification, message: "Route \(path) rendered a Next.js error page.")
            }
        }
    }

    private static func conciseError(_ output: String, fallback: String) -> String {
        let lines = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return fallback }
        let tail = lines.suffix(8).joined(separator: "\n")
        return tail.count > 800 ? String(tail.suffix(800)) : tail
    }
}
