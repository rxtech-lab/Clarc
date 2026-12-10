import Foundation
import os
import RxCodeCore

/// Files an agent sent to the user from its conversation.
///
/// The Mac keeps its own copy, so the conversation still shows a file after
/// the agent's original changes or disappears. Paired phones read an
/// AES-GCM-encrypted copy from Flowcy's transfer storage, which deletes it
/// after `AgentMessagingTool.fileRetentionDays`. The capability to read and
/// decrypt that copy is kept here, never in the model's tool result, and is
/// added only to the messages sent over the encrypted pairing channel.
@MainActor
final class AgentSentFileStore {
    static let shared = AgentSentFileStore()

    nonisolated static let directory: URL = {
        let url = AppSupport.bundleScopedURL.appendingPathComponent("agent-files", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private let indexURL: URL
    private var transfers: [String: AgentFileTransfer]
    private let logger = Logger(subsystem: "com.claudework", category: "AgentSentFileStore")

    init(indexURL: URL = AgentSentFileStore.directory.appendingPathComponent("transfers.json")) {
        self.indexURL = indexURL
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = (try? Data(contentsOf: indexURL)).flatMap { try? decoder.decode([String: AgentFileTransfer].self, from: $0) } ?? [:]
        transfers = saved.filter { !Self.isExpired($0.value) }
        if transfers.count != saved.count { save() }
    }

    /// Copies `source` into the agent's folder of sent files and returns the copy.
    nonisolated static func keepCopy(of source: URL, agentID: UUID) throws -> URL {
        let folder = directory
            .appendingPathComponent(agentID.uuidString, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    func transfer(for path: String) -> AgentFileTransfer? {
        guard let transfer = transfers[path], !Self.isExpired(transfer) else { return nil }
        return transfer
    }

    func record(_ transfer: AgentFileTransfer, for path: String) {
        transfers = transfers.filter { !Self.isExpired($0.value) }
        transfers[path] = transfer
        save()
    }

    private static func isExpired(_ transfer: AgentFileTransfer) -> Bool {
        transfer.expiresAt.map { $0 <= .now } ?? false
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(transfers)
            try data.write(to: indexURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
        } catch {
            logger.error("Saving sent file transfers failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
