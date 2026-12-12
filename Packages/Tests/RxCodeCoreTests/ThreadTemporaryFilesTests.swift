#if os(macOS)
import Foundation
import Testing
@testable import RxCodeCore

struct ThreadTemporaryFilesTests {
    private let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    private var service: ThreadTemporaryFiles { .init(personalRoot: root, sharedRoot: root) }

    private func transcript(_ command: String, start: Date = .distantPast) -> [ChatMessage] {
        let tool = ToolCall(id: "command", name: "Bash", input: ["command": .string(command)], result: "/tmp/rx-output")
        return [
            ChatMessage(role: .user, content: "/tmp/rx-prompt", timestamp: start),
            ChatMessage(role: .assistant, blocks: [.toolCall(tool), .text("/tmp/rx-prose")])
        ]
    }

    private func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    @Test func scopesScratchToSavedUserMessagesAndMeasuresWithoutFollowingLinks() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let messages = transcript("pwd")
        let folder = service.workspace(for: messages[0].id)
        try directory(folder)
        try directory(service.workspace(for: UUID()))
        try Data(repeating: 1, count: 4096).write(to: folder.appending(component: "test"))
        try FileManager.default.createSymbolicLink(at: folder.appending(component: "cycle"), withDestinationURL: root)
        let restored = try JSONDecoder().decode([ChatMessage].self, from: JSONEncoder().encode(messages))
        let items = await service.candidates(messages: restored, through: .now)
        #expect(items.map(\.url.path) == [folder.path])
        let item = try #require(items.first)
        #expect(item.isDirectory && item.isManaged)
        #expect(await item.allocatedBytes() ?? 0 >= 4096)
        #expect(await service.candidates(messages: messages, through: .now, activeThreads: [restored]).isEmpty)
    }

    @Test func legacySuggestionsRequireBoundedShellReferencesAndCreationTime() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["rx-project-groups", "rxcode-rollout.X123", "rx-output", "rx-prompt", "rx-prose", "rx-sub", "rx-prefix", "misc"] {
            try directory(root.appending(component: name))
        }
        let command = "ls /tmp/rx-project-groups/Derived '/private/tmp/rxcode-rollout.X123' /tmp/rx-project-groups /tmp/misc /else/tmp/rx-sub /tmp/rx-prefix*"
        let items = await service.candidates(messages: transcript(command), through: .now)
        #expect(items.map(\.url.lastPathComponent) == ["rx-project-groups", "rxcode-rollout.X123"])
        #expect(items.allSatisfy { !$0.isManaged })
        #expect(await service.candidates(messages: transcript(command, start: .distantFuture), through: .distantFuture).isEmpty)
        #expect(await service.candidates(messages: transcript(command), through: .distantPast).isEmpty)
    }

    @Test func excludesProjectsRepositoriesLinksAndActiveThreads() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appending(path: "rx-project/checkout")
        try directory(project)
        try directory(root.appending(path: "rx-repo/.git"))
        try directory(root.appending(component: "rx-active"))
        try FileManager.default.createSymbolicLink(at: root.appending(component: "rx-link"), withDestinationURL: project)
        let items = await service.candidates(
            messages: transcript("ls /tmp/rx-project /tmp/rx-repo /tmp/rx-active /tmp/rx-link"),
            through: .now, protectedPaths: [project.path], activeThreads: [transcript("cd /tmp/rx-active/bin")]
        )
        #expect(items.isEmpty)
    }

    @Test func automaticCleanupExcludesLegacyReferencesAndRechecksIdleState() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let messages = transcript("ls /tmp/rx-legacy")
        let folder = service.workspace(for: messages[0].id)
        try directory(folder)
        try directory(root.appending(component: "rx-legacy"))
        let selection = await service.candidates(messages: messages, through: .now, managedOnly: true)
        #expect(selection.map(\.url.path) == [folder.path])
        let moved = await service.moveToTrash(selection, messages: messages, through: .now, canMove: { false })
        #expect(moved.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func rejectsReplacedItemsAndCrossThreadSelections() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try directory(root)
        let path = root.appending(component: "rx-file")
        try Data("first".utf8).write(to: path)
        let messages = transcript("cat /tmp/rx-file")
        let selection = await service.candidates(messages: messages, through: .now)
        #expect(selection.count == 1)
        #expect(await service.moveToTrash(selection, messages: transcript("pwd"), through: .now).isEmpty)
        #expect(await service.delete(selection, messages: transcript("pwd"), through: .now).isEmpty)
        try FileManager.default.moveItem(at: path, to: root.appending(component: "previous"))
        try Data("second".utf8).write(to: path)
        #expect(await service.moveToTrash(selection, messages: messages, through: .now).isEmpty)
        #expect(await service.delete(selection, messages: messages, through: .now).isEmpty)
        #expect(try Data(contentsOf: path) == Data("second".utf8))
    }

    @Test func permanentDeleteRemovesConfirmedItemsWithoutFollowingSymlinks() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(component: "outside")
        try directory(outside)
        let sentinel = outside.appending(component: "keep.txt")
        try Data("keep".utf8).write(to: sentinel)
        let messages = transcript("cat /tmp/rx-legacy")
        let folder = service.workspace(for: messages[0].id)
        try directory(folder)
        try FileManager.default.createSymbolicLink(at: folder.appending(component: "link"), withDestinationURL: outside)
        let legacyFile = root.appending(component: "rx-legacy")
        try Data("temp".utf8).write(to: legacyFile)
        let items = await service.candidates(messages: messages, through: .now)
        #expect(items.count == 2)
        #expect(await service.delete(items, messages: messages, through: .now, canDelete: { false }).isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        let deleted = await service.delete(items, messages: messages, through: .now)
        #expect(Set(deleted.map(\.id)) == Set(items.map(\.id)))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path))
        #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
    }

    @Test func exposesOnlyListingAsReadOnly() {
        for tool in [IDEToolRegistry.listThreadTempFiles, IDEToolRegistry.cleanThreadTempFiles] {
            #expect(IDEToolRegistry.allTools.contains { $0.name == tool.name })
            #expect(tool.inputSchema["additionalProperties"] == .bool(false))
            #expect(IDEToolRegistry.readOnlyToolNames.contains(tool.name) == (tool.name == "ide__list_thread_temp_files"))
        }
    }
}
#endif
