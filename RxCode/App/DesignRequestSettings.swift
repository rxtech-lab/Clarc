import Foundation
import ImageIO
import RxCodeCore

/// Stored with the sent message, including a copy of each file for later attempts.
nonisolated struct DesignRequestSettings: Codable, Sendable {
    let model: AgentModel
    let effort: String?
    let baseID: UUID?
    let files: [Attachment.DTO]

    static let maxBytes = 4 * 1024 * 1024
    static func load(_ url: URL) throws -> Attachment.DTO {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey])
        guard info.isRegularFile == true, info.isReadable == true, (info.fileSize ?? 0) > 0 else {
            throw DesignFormatError("Choose a readable, nonempty file.")
        }
        guard (info.fileSize ?? 0) <= maxBytes else { throw DesignFormatError("\(name) exceeds 4 MB.") }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= maxBytes else { throw DesignFormatError("The file size changed. Choose the file again.") }
        if ["png", "jpg", "jpeg"].contains(ext), let source = CGImageSourceCreateWithData(data as CFData, nil),
           let type = CGImageSourceGetType(source) as String?, type == (ext == "png" ? "public.png" : "public.jpeg"),
           CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) != nil {
            let path = AttachmentFactory.attachmentsDirectory.appendingPathComponent("design-\(UUID().uuidString).\(ext)")
            try data.write(to: path, options: .atomic)
            return Attachment(type: .image, name: name, path: path.path, fileSize: Int64(data.count)).dto
        }
        guard AttachmentFactory.textExtensions.contains(ext), ext != "pdf",
              let text = String(data: data, encoding: .utf8), !text.contains("\0"), text.count <= AttachmentFactory.maxTextLength else {
            throw DesignFormatError("\(name) is unsupported. Choose a PNG, JPEG or UTF-8 text file up to 100,000 characters.")
        }
        return Attachment(type: .text, name: name, fileSize: Int64(data.count), textContent: text).dto
    }

    func providerImages() throws -> [BackendSendRequest.Image] {
        try validate()
        return try files.filter { $0.type == "image" }.map { file in
            let url = URL(fileURLWithPath: file.path)
            let data = try Data(contentsOf: url)
            let png = url.pathExtension.lowercased() == "png"
            guard Int64(data.count) == file.fileSize, data.count <= Self.maxBytes,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == (png ? "public.png" : "public.jpeg"),
                  CGImageSourceGetStatus(source) == .statusComplete else {
                throw DesignFormatError("The saved copy of \(file.name) is damaged. Attach a new copy.")
            }
            return .init(data: data, mimeType: png ? "image/png" : "image/jpeg", name: file.name)
        }
    }

    func validate() throws {
        guard files.reduce(Int64(0), { $0 + ($1.fileSize ?? 0) }) <= Self.maxBytes else {
            throw DesignFormatError("Attachments exceed 4 MB in total.")
        }
        for file in files where file.type == "image" {
            guard model.provider == .codex || model.provider == .claudeCode else {
                throw DesignFormatError("\(model.displayName) accepts text files here. Remove \(file.name) or choose Codex or Claude.")
            }
            guard FileManager.default.isReadableFile(atPath: file.path) else {
                throw DesignFormatError("\(file.name) is unavailable. Attach a new copy.")
            }
        }
    }

    var label: String { [model.displayName, effort].compactMap { $0 }.joined(separator: " · ") }
}
