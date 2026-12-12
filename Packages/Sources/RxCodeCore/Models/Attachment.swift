import Foundation
@_exported import struct RxAttachmentField.FieldAttachment

public typealias Attachment = FieldAttachment

extension FieldAttachment {
    /// Name of a text attachment that quotes a selection from a chat transcript.
    public static let selectionName = "Selection"

    /// Whether this quotes text selected in a chat transcript.
    public var isSelection: Bool { type == .text && name == Self.selectionName }

    /// Quotes text selected in a chat transcript.
    public static func selection(_ text: String) -> Self {
        Self(type: .text, name: selectionName, textContent: text)
    }

    public var promptContext: String {
        if isSelection, let text = textContent {
            return "[Selected text from the conversation:\n\(text)\n]"
        }
        if type == .text, let text = textContent {
            return "[Pasted text:\n\(text)\n]"
        }
        if type == .link {
            return "[Link: \(path)]"
        }
        return "[Attached \(type.rawValue): \(path)]"
    }
}

// MARK: - Codable bridge

extension Attachment {
    public struct DTO: Codable, Sendable, Hashable {
        public let id: UUID
        public let type: String
        public let name: String
        public let path: String
        public let fileSize: Int64?
        public let textContent: String?
        public let imageData: Data?
    }

    public var dto: DTO {
        DTO(
            id: id,
            type: type.rawValue,
            name: name,
            path: path,
            fileSize: fileSize,
            textContent: textContent,
            imageData: imageData
        )
    }

    public init(dto: DTO) {
        self.init(
            id: dto.id,
            type: AttachmentType(rawValue: dto.type) ?? .file,
            name: dto.name,
            path: dto.path,
            fileSize: dto.fileSize,
            textContent: dto.textContent,
            imageData: dto.imageData
        )
    }
}

// MARK: - Attachment Factory

public enum AttachmentFactory {

    public static let imageExtensions = FieldAttachment.imageExtensions

    public static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "rst", "csv", "tsv", "log", "json", "jsonl", "ndjson",
        "xml", "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "properties",
        "swift", "py", "js", "ts", "jsx", "tsx", "rb", "go", "rs", "java", "kt", "kts",
        "c", "h", "cpp", "hpp", "cc", "cxx", "cs", "m", "mm", "r", "lua", "pl", "pm",
        "php", "dart", "scala", "clj", "cljs", "ex", "exs", "erl", "hrl", "hs", "elm",
        "html", "htm", "css", "scss", "sass", "less", "vue", "svelte",
        "sh", "bash", "zsh", "fish", "bat", "cmd", "ps1", "psm1",
        "sql", "graphql", "gql", "proto", "thrift",
        "dockerfile", "makefile", "cmake", "gradle", "gemfile", "podfile",
        "gitignore", "gitattributes", "editorconfig", "eslintrc", "prettierrc",
        "lock", "sum", "mod", "resolved", "xcodeproj", "pbxproj", "plist",
        "tf", "hcl", "nix", "dhall",
        "tex", "bib", "sty",
        "pdf",
    ]

    public static func isSupportedExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return imageExtensions.contains(lower) || textExtensions.contains(lower)
    }

    public static func fromFileURL(_ url: URL) -> Attachment? {
        FieldAttachment.file(at: url)
    }

    /// Persisted location for clipboard-pasted images. Lives under Application Support
    /// so files survive temp-dir cleanup and historical messages can still render them.
    public static let attachmentsDirectory: URL = {
        let url = AppSupport.bundleScopedURL.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Materialize in-memory clipboard images to disk so they have a usable file path.
    /// Files are written under `attachmentsDirectory` (persistent) — historically these
    /// went to `FileManager.temporaryDirectory` and got purged, leaving reloaded sessions
    /// with broken image references. The second tuple element is retained for source
    /// compatibility with existing callers; it is now always empty (no cleanup needed).
    public static func resolvingClipboardImages(_ attachments: [Attachment]) -> (resolved: [Attachment], tempPaths: [String]) {
        let resolved = attachments.map { attachment -> Attachment in
            guard attachment.type == .image, attachment.path.isEmpty,
                  let data = attachment.imageData else { return attachment }
            let url = attachmentsDirectory
                .appendingPathComponent("rxcode-img-\(UUID().uuidString.prefix(8)).png")
            guard (try? data.write(to: url)) != nil else { return attachment }
            return Attachment(id: attachment.id, type: .image, name: attachment.name,
                              path: url.path, fileSize: Int64(data.count), imageData: data)
        }
        return (resolved, [])
    }

    public static func fromURL(_ url: URL) -> Attachment {
        let domain = url.host?.replacingOccurrences(of: "www.", with: "") ?? url.absoluteString
        return Attachment(type: .link, name: domain, path: url.absoluteString)
    }

    public static let longTextThreshold = 200
    public static let maxTextLength = 100_000

    public static func fromLongText(_ text: String) -> Attachment {
        let truncated = text.count > maxTextLength ? String(text.prefix(maxTextLength)) : text
        let lineCount = truncated.components(separatedBy: .newlines).count
        let charCount = truncated.count
        let suffix = text.count > maxTextLength ? " (truncated)" : ""
        let name = "Pasted text (\(lineCount) lines, \(charCount) chars\(suffix))"

        return Attachment(type: .text, name: name, textContent: truncated)
    }
}
