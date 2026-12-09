import Foundation

/// A repository directory can hold several installed variants and resumable downloads.
nonisolated enum LocalModelFileRemoval {
    static func remove(
        directory: URL, in root: URL, files: Set<String>, siblingFiles: Set<String>, hasSiblings: Bool,
        resumableTransfers: Set<String> = [], primaryFile: String? = nil
    ) throws {
        let fm = FileManager.default
        let folder = directory.resolvingSymlinksInPath().standardizedFileURL
        guard folder.deletingLastPathComponent().path == root.resolvingSymlinksInPath().standardizedFileURL.path,
              folder.lastPathComponent == directory.lastPathComponent,
              ![".", "..", ".downloads"].contains(directory.lastPathComponent)
        else { throw CocoaError(.fileWriteInvalidFileName) }

        // The index uses the primary GGUF file to recognize an installation on
        // launch. Keep it until the other files are gone so a failure is retryable.
        func primaryLast(_ lhs: String, _ rhs: String) -> Bool {
            if lhs == primaryFile { return false }
            if rhs == primaryFile { return true }
            return lhs < rhs
        }
        do {
            if hasSiblings {
                for name in files.subtracting(siblingFiles).sorted(by: primaryLast) {
                    let file = folder.appending(path: name)
                    let relative = name.split(separator: "/", omittingEmptySubsequences: false)
                    guard !relative.contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }),
                          relative.first != ".downloads",
                          file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path ==
                            file.deletingLastPathComponent().standardizedFileURL.path
                    else { throw CocoaError(.fileWriteInvalidFileName) }
                    do { try fm.removeItem(at: file) }
                    catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
                }
                return
            }

            // Staging belongs to the Downloads window. Preserve resumable transfers
            // while deleting unindexed companions, nested weights and partial files.
            let items = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            for item in items.sorted(by: { primaryLast($0.lastPathComponent, $1.lastPathComponent) }) {
                if item.lastPathComponent == ".downloads", !resumableTransfers.isEmpty,
                   try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true {
                    for transfer in try fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)
                    where !resumableTransfers.contains(transfer.lastPathComponent) {
                        try fm.removeItem(at: transfer)
                    }
                    if !(try fm.contentsOfDirectory(atPath: item.path)).isEmpty { continue }
                }
                try fm.removeItem(at: item)
            }
            if try fm.contentsOfDirectory(atPath: folder.path).isEmpty {
                try fm.removeItem(at: folder)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // A missing repository is already clean. Other failures must reach the UI.
            if fm.fileExists(atPath: folder.path) { throw error }
        }
    }
}

extension LocalModelStore {
    func removeInstalledFiles(for model: LocalModelInfo) async throws {
        let root = modelsRoot
        let directory = model.directory(in: root)
        let siblings = installed.filter { $0.id != model.id && $0.directory(in: root) == directory }
        func fileNames(_ entry: LocalModelInfo) -> [String] {
            entry.files + (companionFiles(for: entry) + discoveredCompanions(for: entry)).map(\.localName)
        }
        let files = Set(fileNames(model))
        let siblingFiles = Set(siblings.flatMap { fileNames($0) })
        let resumableTransfers = Set(DownloadCenter.shared.items.compactMap { item -> String? in
            guard item.phase != .finished, let recovery = item.recovery,
                  recovery.directory.standardizedFileURL.path == directory.standardizedFileURL.path else { return nil }
            return recovery.stagingDirectory.lastPathComponent
        })
        try await Task.detached {
            try LocalModelFileRemoval.remove(directory: directory, in: root, files: files,
                                             siblingFiles: siblingFiles, hasSiblings: !siblings.isEmpty,
                                             resumableTransfers: resumableTransfers,
                                             primaryFile: model.format == .gguf ? model.files.first : nil)
        }.value
    }
}
