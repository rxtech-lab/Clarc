import CryptoKit
import Foundation
import ImageIO

public struct CloudCachedConversation: Codable, Equatable, Sendable {
    public var messages: [CloudMessage]
    public var lastReceivedSeq: Int
    public var lastReadSeq: Int
    public var updatedAt: Date

    public init(
        messages: [CloudMessage] = [],
        lastReceivedSeq: Int = 0,
        lastReadSeq: Int = 0,
        updatedAt: Date = .now
    ) {
        self.messages = messages
        self.lastReceivedSeq = lastReceivedSeq
        self.lastReadSeq = lastReadSeq
        self.updatedAt = updatedAt
    }
}

/// Persistent disk cache for Cloud Agents (directory, conversations/messages, avatars, and downloaded attachments),
/// isolated per account ID so signing out or switching accounts never mixes cached data.
public actor CloudAgentCache {
    public static let shared = CloudAgentCache()

    private let rootURL: URL
    private let avatars: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 128
        return cache
    }()
    private var avatarLoads: [URL: Task<CGImage, Error>] = [:]
    private let fileManager = FileManager.default
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else if AppSupport.isTestProcess {
            self.rootURL = AppSupport.bundleScopedURL
                .appendingPathExtension("caches")
                .appendingPathComponent("CloudAgents", isDirectory: true)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootURL = caches
                .appendingPathComponent("RxCode", isDirectory: true)
                .appendingPathComponent("CloudAgents", isDirectory: true)
        }
    }

    // MARK: - Directory (contacts, groups, direct conversations)

    public func loadDirectory(accountID: String) -> CloudContactsPayload? {
        let url = directoryURL(accountID: accountID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(CloudContactsPayload.self, from: data)
    }

    public func saveDirectory(_ payload: CloudContactsPayload, accountID: String) {
        let url = directoryURL(accountID: accountID)
        writeJSON(payload, to: url)
    }

    // MARK: - Conversations & Messages

    public func loadConversation(accountID: String, conversationId: String) -> CloudCachedConversation? {
        let url = conversationURL(accountID: accountID, conversationId: conversationId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(CloudCachedConversation.self, from: data)
    }

    public func saveConversation(_ cached: CloudCachedConversation, accountID: String, conversationId: String) {
        let url = conversationURL(accountID: accountID, conversationId: conversationId)
        writeJSON(cached, to: url)
    }

    public func removeConversation(accountID: String, conversationId: String) {
        let url = conversationURL(accountID: accountID, conversationId: conversationId)
        try? fileManager.removeItem(at: url)
    }

    // MARK: - Avatars

    /// Multiple views and poses can request the same sheet. Keep the load alive
    /// when one view disappears, and only persist images that decode successfully.
    func avatarImage(accountID: String, agentId: String, revision: String,
                     decode: @escaping @Sendable (Data) throws -> CGImage = CloudAgentCache.decodeAvatar,
                     download: @escaping @Sendable () async throws -> Data) async throws -> CGImage {
        try Task.checkCancellation()
        guard !accountID.isEmpty else { return try decode(await download()) }
        let url = avatarURL(accountID: accountID, agentId: agentId, revision: revision)
        if let image = avatars.object(forKey: url as NSURL) { return image }
        if let load = avatarLoads[url] { return try await load.value }
        let load = Task {
            defer { if !Task.isCancelled { avatarLoads[url] = nil } }
            try Task.checkCancellation()
            let image: CGImage
            if let data = try? Data(contentsOf: url), let cached = try? decode(data) {
                image = cached
            } else {
                let data = try await download()
                try Task.checkCancellation()
                image = try decode(data)
                _ = writeData(data, to: url)
            }
            avatars.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
            return image
        }
        avatarLoads[url] = load
        return try await load.value
    }

    nonisolated private static func decodeAvatar(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CloudAgentClientError.invalidResponse
        }
        return image
    }

    public func avatarData(accountID: String, agentId: String, revision: String) -> Data? {
        let url = avatarURL(accountID: accountID, agentId: agentId, revision: revision)
        return try? Data(contentsOf: url)
    }

    public func saveAvatarData(_ data: Data, accountID: String, agentId: String, revision: String) {
        guard !data.isEmpty else { return }
        let url = avatarURL(accountID: accountID, agentId: agentId, revision: revision)
        if writeData(data, to: url) { avatars.removeObject(forKey: url as NSURL) }
    }

    // MARK: - Attachments

    /// Deterministic local file path for a cached attachment.
    public nonisolated func attachmentFileURL(accountID: String, attachmentId: String, filename: String) -> URL {
        let safeName = Self.sanitizeFilename(filename)
        return Self.accountDirectory(root: rootURL, accountID: accountID)
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent(Self.hash(attachmentId), isDirectory: true)
            .appendingPathComponent(safeName, isDirectory: false)
    }

    public nonisolated func existingAttachmentFileURL(accountID: String, attachmentId: String, filename: String) -> URL? {
        let url = attachmentFileURL(accountID: accountID, attachmentId: attachmentId, filename: filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func cachedAttachmentURL(accountID: String, attachmentId: String, filename: String) -> URL? {
        let url = attachmentFileURL(accountID: accountID, attachmentId: attachmentId, filename: filename)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    public func saveAttachmentData(_ data: Data, accountID: String, attachmentId: String, filename: String) -> URL? {
        guard !data.isEmpty else { return nil }
        let url = attachmentFileURL(accountID: accountID, attachmentId: attachmentId, filename: filename)
        return writeData(data, to: url) ? url : nil
    }

    // MARK: - Maintenance

    public func clearAccount(_ accountID: String) {
        let dir = Self.accountDirectory(root: rootURL, accountID: accountID)
        avatars.removeAllObjects()
        for (url, load) in avatarLoads where url.deletingLastPathComponent().deletingLastPathComponent() == dir {
            load.cancel()
            avatarLoads[url] = nil
        }
        try? fileManager.removeItem(at: dir)
    }

    // MARK: - Helpers

    private func directoryURL(accountID: String) -> URL {
        Self.accountDirectory(root: rootURL, accountID: accountID)
            .appendingPathComponent("directory.json", isDirectory: false)
    }

    private func conversationURL(accountID: String, conversationId: String) -> URL {
        Self.accountDirectory(root: rootURL, accountID: accountID)
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("\(Self.hash(conversationId)).json", isDirectory: false)
    }

    private func avatarURL(accountID: String, agentId: String, revision: String) -> URL {
        Self.accountDirectory(root: rootURL, accountID: accountID)
            .appendingPathComponent("avatars", isDirectory: true)
            .appendingPathComponent("\(Self.hash("\(agentId):\(revision)")).img", isDirectory: false)
    }

    private func writeJSON<Value: Encodable>(_ value: Value, to url: URL) {
        guard let data = try? encoder.encode(value) else { return }
        _ = writeData(data, to: url)
    }

    @discardableResult
    private func writeData(_ data: Data, to url: URL) -> Bool {
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func accountDirectory(root: URL, accountID: String) -> URL {
        root.appendingPathComponent(hash(accountID), isDirectory: true)
    }

    private nonisolated static func hash(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func sanitizeFilename(_ name: String) -> String {
        let component = (name as NSString).lastPathComponent
        let cleaned = component
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "attachment"
        }
        return String(cleaned.prefix(160))
    }
}
