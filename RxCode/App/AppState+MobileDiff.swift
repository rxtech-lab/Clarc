import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

// MARK: - Mobile File Diff & Snapshot Budget Helpers

extension AppState {
    /// Strips per-file `originalContent` / `modifiedContent` once the running
    /// total of attached snapshots would push the encoded reply past the
    /// relay's 10 MiB envelope cap. Order is preserved so earlier files in the
    /// thread keep their snapshot-pair diff; later files fall back to the
    /// `fullFileDiff` already attached on each `SyncFileEdit`.
    nonisolated static func applySnapshotBudget(to edits: [SyncFileEdit]) -> [SyncFileEdit] {
        // Conservative budget — leaves headroom for hunks, full-file diffs,
        // uncommitted git changes, JSON escaping, and base64 envelope overhead.
        let totalBudget = 4 * 1024 * 1024
        let perFileCap = 512 * 1024
        var remaining = totalBudget
        return edits.map { edit in
            let pairSize = (edit.originalContent?.utf8.count ?? 0)
                + (edit.modifiedContent?.utf8.count ?? 0)
            guard pairSize > 0, pairSize <= perFileCap, pairSize <= remaining else {
                return SyncFileEdit(
                    path: edit.path,
                    name: edit.name,
                    containsWrite: edit.containsWrite,
                    hunks: edit.hunks,
                    fullFileDiff: edit.fullFileDiff,
                    originalContent: nil,
                    modifiedContent: nil
                )
            }
            remaining -= pairSize
            return edit
        }
    }

    nonisolated static func mobileFullFileDiff(for edit: FileEditSummary) async -> String? {
        await Task.detached(priority: .utility) {
            let current = edit.modifiedContent ?? (edit.isDeleted
                ? ""
                : try? String(contentsOfFile: edit.path, encoding: .utf8))
            let lines = DiffComputation.buildThreadEditDiff(
                originalContent: edit.originalContent,
                modifiedContent: current,
                hunks: edit.hunks,
                preferHunks: edit.hasExternalInterleaving
            )
            guard !lines.isEmpty else { return nil }
            let oldCount = lines.count { $0.oldLineNumber != nil }
            let newCount = lines.count { $0.newLineNumber != nil }
            let rows = lines.map(\.text).joined(separator: "\n")
            guard oldCount > 0 || newCount > 0 else { return rows }
            return "@@ -\(oldCount > 0 ? 1 : 0),\(oldCount) +\(newCount > 0 ? 1 : 0),\(newCount) @@\n" + rows
        }.value
    }
}

// MARK: - Remote File Preview

enum MobileRemoteFileReadError: LocalizedError {
    case unreadable
    case binary

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "File could not be opened."
        case .binary:
            return "Binary file — preview not available."
        }
    }
}

extension AppState {
    nonisolated static func isPath(_ path: String, underAnyProject projectPaths: [String]) -> Bool {
        let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        return projectPaths.contains { projectPath in
            let root = URL(fileURLWithPath: projectPath).standardizedFileURL.path
            return standardizedPath == root || standardizedPath.hasPrefix(root + "/")
        }
    }

    nonisolated static func readMobilePreviewFile(path: String) throws -> (content: String, truncated: Bool) {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes[.size] as? Int) ?? 0
        let byteLimit = 1_500_000
        let truncated = size > byteLimit

        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            throw MobileRemoteFileReadError.unreadable
        }
        defer { try? handle.close() }

        let data = try handle.read(upToCount: min(size, byteLimit)) ?? Data()
        guard let content = String(data: data, encoding: .utf8) else {
            throw MobileRemoteFileReadError.binary
        }
        return (content, truncated)
    }
}
