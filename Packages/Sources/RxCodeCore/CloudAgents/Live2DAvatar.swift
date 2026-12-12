import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A published Flowcy rig. Texture names, unlike signed download URLs, do not expire.
public struct Live2DAvatar: Codable, Sendable, Hashable {
    public let version: String
    public let modelUrl: String
    public let mocUrl: String
    public let textureUrls: [String: String]
    public let motionUrls: [String: String]
    public let archiveUrl: String

    public static let layers = ["backHair", "body", "face", "eyeWhites", "irises", "lashes", "closedEyes",
                                "brows", "mouth", "openMouth", "frontHair"]

    public static var files: [String] {
        ["avatar.model3.json", "avatar.moc3"] + layers.map { "textures/\($0).png" }
            + AvatarDesign.presets.map { "motions/\($0).motion3.json" }
    }

    /// Only app-defined paths are materialized. Never interpret an asset path from an untrusted model file.
    public static func validate(_ files: [String: Data]) throws {
        struct Model: Decodable {
            struct References: Decodable {
                struct Motion: Decodable { var File: String }
                var Moc: String
                var Textures: [String]
                var Motions: [String: [Motion]]
            }
            var Version: Int
            var FileReferences: References
        }
        guard let model = files["avatar.model3.json"],
              model.count <= 512 * 1024,
              let decoded = try? JSONDecoder().decode(Model.self, from: model), decoded.Version == 3,
              decoded.FileReferences.Moc == "avatar.moc3",
              let moc = files["avatar.moc3"], moc.count > 64, moc.starts(with: "MOC3".utf8),
              Set(decoded.FileReferences.Textures) == Set(layers.map { "textures/\($0).png" }),
              Set(decoded.FileReferences.Motions.values.flatMap { $0.map(\.File) }) ==
                Set(AvatarDesign.presets.map { "motions/\($0).motion3.json" }),
              Self.files.allSatisfy({ files[$0]?.isEmpty == false }) else {
            throw CloudAgentClientError.invalidResponse
        }
    }

    public static func previewTexture(_ data: Data, pixels: Int = 640) throws -> CGImage {
        guard data.count < 24 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) == UTType.png.identifier as CFString,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(height), width * 4 == height * 3,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw CloudAgentClientError.invalidResponse }
        return image
    }

    public func preview(api: CloudAgentClient, agentID: String) async throws -> [String: CGImage] {
        try await withThrowingTaskGroup(of: (String, CGImage).self) { group in
            for layer in Self.layers {
                guard let url = textureUrls[layer] else { throw CloudAgentClientError.invalidResponse }
                group.addTask {
                    let image = try await CloudAgentCache.shared.avatarImage(
                        accountID: api.accountID ?? "", agentId: agentID, revision: "live2d|\(version)|\(layer)",
                        decode: { try Self.previewTexture($0) }
                    ) { try await api.live2DData(url, agentID: agentID) }
                    return (layer, image)
                }
            }
            var images: [String: CGImage] = [:]
            for try await (layer, image) in group { images[layer] = image }
            return images
        }
    }

    public func motion(_ pose: String, api: CloudAgentClient, agentID: String) async throws -> Data {
        guard AvatarDesign.presets.contains(pose), let url = motionUrls[pose] else {
            throw CloudAgentClientError.invalidResponse
        }
        let revision = "live2d|\(version)|motion|\(pose)"
        let cache = CloudAgentCache.shared
        if let id = api.accountID, let data = await cache.avatarData(accountID: id, agentId: agentID, revision: revision) {
            return data
        }
        let data = try await api.live2DData(url, agentID: agentID)
        try Task.checkCancellation()
        if let id = api.accountID, data.count < 512 * 1024 {
            await cache.saveAvatarData(data, accountID: id, agentId: agentID, revision: revision)
        }
        return data
    }

    public func archive(api: CloudAgentClient, agentID: String) async throws -> Data {
        let bytes = try await api.live2DData(archiveUrl, agentID: agentID)
        guard bytes.starts(with: [0x50, 0x4b, 3, 4]) else { throw CloudAgentClientError.invalidResponse }
        return bytes
    }
}

extension CloudAgentClient {
    fileprivate func live2DData(_ address: String, agentID: String?) async throws -> Data {
        guard let url = URL(string: address) else { throw CloudAgentClientError.invalidResponse }
        if url.scheme != nil { return try await storageData(url: url, operation: "Live2D download") }
        guard let agentID, let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "key" })?.value else { throw CloudAgentClientError.invalidResponse }
        return try await avatarPreview(agentId: agentID, key: key)
    }

    /// Local designs stay on the Mac until the user approves the reference for Cloud rigging.
    public func buildLive2D(reference: Data) async throws -> [String: Data] {
        struct Result: Decodable { let avatarLive2D: Live2DAvatar }
        let upload = try await uploadAttachment(conversationId: nil, filename: "design.jpg",
                                                contentType: "image/jpeg", data: reference)
        let payload = try await authenticatedData(["avatar", "live2d"], method: "POST",
                                                  body: ["referenceId": .string(upload.id)], timeout: 360)
        let rig = try JSONDecoder().decode(Result.self, from: payload).avatarLive2D
        var urls = ["avatar.model3.json": rig.modelUrl, "avatar.moc3": rig.mocUrl]
        for name in Live2DAvatar.layers { urls["textures/\(name).png"] = rig.textureUrls[name] }
        for pose in AvatarDesign.presets { urls["motions/\(pose).motion3.json"] = rig.motionUrls[pose] }
        return try await withThrowingTaskGroup(of: (String, Data).self) { group in
            for (path, address) in urls {
                group.addTask { (path, try await live2DData(address, agentID: nil)) }
            }
            var files: [String: Data] = [:]
            for try await (path, bytes) in group { files[path] = bytes }
            try Live2DAvatar.validate(files)
            return files
        }
    }
}

extension CloudAgentClient {
    /// Stage only the files that belong to the rig. Publication waits for every PUT.
    public func publishLive2D(
        agentId: String, files: [String: Data],
        progress: @escaping @MainActor @Sendable (Int) -> Void = { _ in }
    ) async throws -> CloudAgentContact {
        struct Ticket: Decodable {
            struct Upload: Decodable {
                let url: URL
                let headers: [String: String]
            }
            let uploadId: String
            let uploads: [String: Upload]
        }
        try Live2DAvatar.validate(files)
        let names = Live2DAvatar.files
        guard Set(files.keys) == Set(names),
              files.allSatisfy({ path, data in data.count <= (path.hasSuffix(".png") ? 15 * 1024 * 1024 : 512 * 1024) }),
              files.values.reduce(0, { $0 + $1.count }) <= 128 * 1024 * 1024 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let route = ["agents", agentId, "avatar", "import"]
        let ticket = try await request(route, method: "POST", body: [
            "files": .object(files.mapValues { .number(Double($0.count)) })
        ], as: Ticket.self)
        guard !ticket.uploadId.isEmpty, Set(ticket.uploads.keys) == Set(names) else {
            throw CloudAgentClientError.invalidResponse
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var completed = 0
            for (index, path) in names.enumerated() {
                if index >= 4 {
                    try await group.next()
                    completed += 1
                    await progress(completed)
                }
                try Task.checkCancellation()
                guard let upload = ticket.uploads[path], let bytes = files[path] else {
                    throw CloudAgentClientError.invalidResponse
                }
                group.addTask {
                    try await uploadToStorage(upload.url, headers: upload.headers, data: bytes)
                }
            }
            for try await _ in group {
                completed += 1
                await progress(completed)
            }
        }
        try Task.checkCancellation()
        let result = try await authenticatedData(route, method: "POST",
                                                  body: ["uploadId": .string(ticket.uploadId)], timeout: 180)
        let profile = try JSONDecoder().decode(AvatarResponse.self, from: result).profile
        guard profile.id == agentId, profile.avatarLive2D != nil else { throw CloudAgentClientError.invalidResponse }
        return profile
    }
}
