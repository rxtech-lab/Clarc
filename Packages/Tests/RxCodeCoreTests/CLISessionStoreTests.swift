import Foundation
import Testing
@testable import RxCodeCore

@Suite("CLI transcript loading")
struct CLISessionStoreTests {
    private let projectsRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let cwd = "/projects/example"
    private let sid = UUID().uuidString
    private let projectId = UUID()
    private let transcript = #"{"type":"user","message":{"content":"Saved message"}}"#

    private func write(_ text: String, sid: String, cwd: String) throws {
        let directory = CLIProjectsDirectory.directory(forCwd: cwd, in: projectsRoot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: directory.appendingPathComponent("\(sid).jsonl"))
    }

    @Test("Repeated reads skip a missing transcript until discovery finds it")
    func skipMissingUntilDiscovered() async throws {
        defer { try? FileManager.default.removeItem(at: projectsRoot) }
        let store = CLISessionStore(metaStore: SessionMetaStore(), projectsRoot: projectsRoot)
        let otherID = UUID().uuidString
        try write(transcript, sid: otherID, cwd: cwd)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId) == nil)

        // A second disk lookup would now succeed. Both read paths must reuse the miss.
        try write(transcript, sid: sid, cwd: cwd)
        #expect(await store.resolveExistingJsonlURL(sid: sid, cwd: cwd) == nil)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId) == nil)
        #expect(await store.loadFullSession(sid: otherID, cwd: cwd, projectId: projectId)?.messages.count == 1)

        _ = await store.sessionFiles(forCwd: cwd)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId)?.messages.first?.content == "Saved message")
    }

    @Test("A completed turn can rediscover a transcript in a worktree")
    func recheckMissingInWorktree() async throws {
        defer { try? FileManager.default.removeItem(at: projectsRoot) }
        let store = CLISessionStore(metaStore: SessionMetaStore(), projectsRoot: projectsRoot)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId) == nil)

        try write(transcript, sid: sid, cwd: "/worktrees/feature")
        let url = await store.resolveExistingJsonlURL(sid: sid, cwd: cwd, recheckMissing: true)
        #expect(url?.lastPathComponent == "\(sid).jsonl")
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId)?.messages.first?.content == "Saved message")
    }

    @Test("A miss for one working directory allows a new working directory to resolve the session")
    func loadAfterWorkingDirectoryChanges() async throws {
        defer { try? FileManager.default.removeItem(at: projectsRoot) }
        let store = CLISessionStore(metaStore: SessionMetaStore(), projectsRoot: projectsRoot)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId) == nil)

        let worktree = "/worktrees/feature"
        try write(transcript, sid: sid, cwd: worktree)
        #expect(await store.loadFullSession(sid: sid, cwd: worktree, projectId: projectId)?.messages.count == 1)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId)?.messages.count == 1)
    }

    @Test("An inconclusive directory scan is retried")
    func retryAfterLookupError() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: projectsRoot) }
        let store = CLISessionStore(metaStore: SessionMetaStore(), projectsRoot: projectsRoot)
        // A symlink loop causes a lookup error even when the test has elevated permissions.
        try fm.createSymbolicLink(at: projectsRoot, withDestinationURL: projectsRoot)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId) == nil)

        try fm.removeItem(at: projectsRoot)
        try write(transcript, sid: sid, cwd: cwd)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId)?.messages.count == 1)
    }

    @Test("A partial transcript remains readable once its write finishes")
    func retryIncompleteTranscript() async throws {
        defer { try? FileManager.default.removeItem(at: projectsRoot) }
        let store = CLISessionStore(metaStore: SessionMetaStore(), projectsRoot: projectsRoot)
        try write("{", sid: sid, cwd: cwd)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId) == nil)

        try write(transcript, sid: sid, cwd: cwd)
        #expect(await store.loadFullSession(sid: sid, cwd: cwd, projectId: projectId)?.messages.first?.content == "Saved message")
    }
}
