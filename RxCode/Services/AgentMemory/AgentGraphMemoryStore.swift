import CryptoKit
import Foundation
import RxCodeCore

/// Serializes read-modify-write transactions across views and agent calls. A
/// separate versioned file for each scope keeps notes and documents independent.
actor AgentGraphMemoryStore {
    static let shared = AgentGraphMemoryStore()

    func read(scope: MemoryDatabaseScope, in workspace: URL) throws -> AgentMemoryGraph {
        let file = fileURL(scope: scope, workspace: workspace)
        do {
            return try JSONDecoder().decode(AgentMemoryGraph.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AgentMemoryGraph()
        }
    }

    func apply(_ change: AgentMemoryGraph.Change, scope: MemoryDatabaseScope, in workspace: URL) throws -> AgentMemoryGraph {
        var graph = try read(scope: scope, in: workspace)
        try graph.apply(change)
        let file = fileURL(scope: scope, workspace: workspace)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(graph).write(to: file, options: .atomic)
        return graph
    }

    private func fileURL(scope: MemoryDatabaseScope, workspace: URL) -> URL {
        let agent = SHA256.hash(data: Data(scope.agent.utf8)).map { String(format: "%02x", $0) }.joined()
        return workspace.appending(path: "AgentGraphMemory/v1", directoryHint: .isDirectory)
            .appending(path: agent, directoryHint: .isDirectory)
            .appending(path: scope.project.uuidString.lowercased() + ".json")
    }
}
