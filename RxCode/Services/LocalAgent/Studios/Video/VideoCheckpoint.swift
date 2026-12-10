import Foundation
import RxCodeCore

nonisolated enum VideoCheckpoint {
    struct MissingFiles: LocalizedError {
        let files: [String]

        var errorDescription: String? {
            let names = files.prefix(4).joined(separator: ", ")
            let otherFiles = files.count > 4 ? " and \(files.count - 4) more" : ""
            return "The checkpoint is incomplete (\(names)\(otherFiles)). Reopen Local Models and download the complete checkpoint converted for mlx-video."
        }
    }

    private struct ShardIndex: Decodable {
        let weight_map: [String: String]
    }

    static func verify(_ model: LocalModelInfo, root: URL, rules: VideoModelRules) throws {
        let directory = model.directory(in: root).resolvingSymlinksInPath()
        let inventory = Set(model.files)
        var required = inventory.union(rules.requiredFiles)
        var missing: Set<String> = []

        switch rules.target {
        case .ltxDev, .ltxDistilled:
            let components = ["transformer", "text_encoder", "vae/decoder"]
                + (rules.requiresStartImage ? ["vae/encoder"] : [])
            for name in components where !inventory.contains(where: { $0.hasPrefix(name + "/") && $0.hasSuffix(".safetensors") }) {
                missing.insert(name + " weights")
            }
            if !inventory.contains(where: { $0.hasPrefix("text_projections/") && $0.hasSuffix(".safetensors") })
                && !inventory.contains(where: { $0.hasPrefix("ltx-2-19") && $0.hasSuffix(".safetensors") }) {
                missing.insert("text projection weights")
            }
            if rules.target == .ltxDistilled, !inventory.contains(where: {
                !$0.contains("/") && $0.contains("spatial-upscaler-x2") && $0.hasSuffix(".safetensors")
            }) {
                missing.insert("2× spatial upscaler weights")
            }
        case .wan:
            let dual = inventory.contains("low_noise_model.safetensors") || inventory.contains("high_noise_model.safetensors")
            required.formUnion(dual ? ["low_noise_model.safetensors", "high_noise_model.safetensors"] : ["model.safetensors"])
        case .stableDiffusion:
            return
        }

        for path in required.sorted() where path.hasSuffix(".safetensors.index.json") {
            try Task.checkCancellation()
            guard let url = checkpointFile(path, in: directory),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32_000_000,
                  let data = try? Data(contentsOf: url), let index = try? JSONDecoder().decode(ShardIndex.self, from: data),
                  !index.weight_map.isEmpty else {
                missing.insert(path)
                continue
            }
            let prefix = (path as NSString).deletingLastPathComponent
            for shard in Set(index.weight_map.values) {
                guard shard.hasSuffix(".safetensors"), VideoModelRules.isCheckpointPath(shard) else {
                    missing.insert(path)
                    continue
                }
                required.insert(prefix.isEmpty ? shard : prefix + "/" + shard)
            }
        }
        var checkedShardGroups = Set<String>()
        for path in required.sorted() {
            guard let shard = path.wholeMatch(of: #/(.*-)([0-9]+)-of-([0-9]+)\.safetensors/#),
                  let number = Int(shard.output.2), let total = Int(shard.output.3),
                  (1...4096).contains(total), number <= total, number > 0 else { continue }
            let prefix = shard.output.1
            let width = shard.output.2.count
            guard checkedShardGroups.insert("\(prefix)\(width)-of-\(shard.output.3)").inserted else { continue }
            for index in 1...total {
                let digits = String(index)
                let padding = String(repeating: "0", count: max(0, width - digits.count))
                required.insert("\(prefix)\(padding)\(digits)-of-\(shard.output.3).safetensors")
            }
        }
        for path in required.sorted() {
            try Task.checkCancellation()
            guard let url = checkpointFile(path, in: directory),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
                  model.expectedFileSizes?[path].map({ $0 <= 0 || $0 == Int64(size) }) ?? true else {
                missing.insert(path)
                continue
            }
            if path.hasSuffix(".safetensors"), model.expectedFileSizes?[path] == nil,
               !hasCompleteWeights(at: url, size: size) {
                missing.insert(path)
            }
        }
        if !missing.isEmpty { throw MissingFiles(files: missing.sorted()) }
    }

    private static func checkpointFile(_ path: String, in directory: URL) -> URL? {
        guard VideoModelRules.isCheckpointPath(path) else { return nil }
        let file = directory.appending(path: path).resolvingSymlinksInPath()
        guard file.path.hasPrefix(directory.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return file
    }

    // Older downloads have no recorded file lengths. Compare the weights'
    // final declared byte offset against the on-disk payload length.
    private static func hasCompleteWeights(at file: URL, size: Int) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 8), prefix.count == 8 else { return false }
        let count = prefix.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard count > 0, count <= 32_000_000, size > Int(count) + 8,
              let header = try? handle.read(upToCount: Int(count)), header.count == Int(count),
              let tensors = try? JSONSerialization.jsonObject(with: header) as? [String: Any] else { return false }
        let lastByte = tensors.values.compactMap { ($0 as? [String: Any])?["data_offsets"] as? [Int] }
            .compactMap(\.last).max()
        return lastByte == size - Int(count) - 8
    }
}
