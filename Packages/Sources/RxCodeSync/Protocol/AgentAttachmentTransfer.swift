import CryptoKit
import Foundation
import ImageIO
import RxCodeCore
import UniformTypeIdentifiers

/// Only this reference travels over the encrypted pairing channel.
public struct AgentAttachmentReference: Codable, Sendable {
    public let ticket: String
    public let key: Data
    public let filename: String
    public let size: Int
    public let expiresAt: Date?

    public init(ticket: String, key: Data, filename: String, size: Int, expiresAt: Date? = nil) {
        self.ticket = ticket
        self.key = key
        self.filename = filename
        self.size = size
        self.expiresAt = expiresAt
    }

    public init(photo: AgentPhotoReference) {
        self.init(ticket: photo.ticket, key: photo.key, filename: photo.filename, size: photo.size, expiresAt: photo.expiresAt)
    }
}

public enum AgentAttachmentTransfer {
    public static let maximumSize = 25 * 1024 * 1024

    static let endpoint = URL(string: "https://www.flowcy.dev/api/v1/rxcode/agent-attachments")!

    public struct Registration: Codable, Sendable {
        struct Upload: Codable, Sendable {
            let url: URL
            let headers: [String: String]
        }
        public let ticket: String
        let upload: Upload
        let expiresAt: TimeInterval?

        init(ticket: String, upload: Upload, expiresAt: TimeInterval? = nil) {
            self.ticket = ticket
            self.upload = upload
            self.expiresAt = expiresAt
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            ticket = try container.decode(String.self, forKey: .ticket)
            upload = try container.decode(Upload.self, forKey: .upload)
            // Flowcy returns ISO 8601. Keep encoding Unix seconds for older paired clients.
            if let timestamp = try? container.decode(String.self, forKey: .expiresAt) {
                let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                guard let expiry = (try? fractional.parse(timestamp)) ?? (try? Date.ISO8601FormatStyle().parse(timestamp)) else {
                    throw DecodingError.dataCorruptedError(forKey: .expiresAt, in: container,
                                                           debugDescription: "Expected an ISO 8601 expiration date.")
                }
                expiresAt = expiry.timeIntervalSince1970
            } else {
                expiresAt = try container.decodeIfPresent(TimeInterval.self, forKey: .expiresAt)
            }
        }
    }

    private struct RegistrationRequest: Encodable {
        let size: Int
        let purpose: String?
    }

    /// Prepare the bytes and filename before counting or encrypting the upload.
    public static func prepareUpload(_ data: Data, filename: String, requiresImage: Bool = false) throws
        -> (data: Data, filename: String, isImage: Bool) {
        let name = filename as NSString
        let ext = name.pathExtension.lowercased()
        let declaredImage = AttachmentFactory.imageExtensions.contains(ext)
            || UTType(filenameExtension: ext)?.conforms(to: .image) == true
        let source = CGImageSourceCreateWithData(data as CFData, nil)
        let sourceType = source.flatMap { CGImageSourceGetType($0) } as String?
        let detectedImage = sourceType != nil && sourceType != UTType.pdf.identifier
        if requiresImage || declaredImage || detectedImage {
            guard let webp = WebPEncoder.encode(imageData: data) else { throw TransferError.imageEncodingFailed }
            guard webp.count <= maximumSize else { throw TransferError.tooLarge }
            return (webp, name.deletingPathExtension + ".webp", true)
        }
        guard data.count <= maximumSize else { throw TransferError.tooLarge }
        return (data, filename, false)
    }

    public static func register(size: Int, token: String) async throws -> Registration {
        try await register(size: size, token: token, purpose: nil, endpoint: endpoint)
    }

    private static func register(size: Int, token: String, purpose: String?, endpoint: URL) async throws -> Registration {
        guard (0...maximumSize).contains(size) else { throw TransferError.tooLarge }
        var register = URLRequest(url: endpoint)
        register.httpMethod = "POST"
        register.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        register.setValue("application/json", forHTTPHeaderField: "Content-Type")
        register.httpBody = try JSONEncoder().encode(RegistrationRequest(size: size + 28, purpose: purpose))
        let (response, status) = try await URLSession.shared.data(for: register)
        try check(status)
        return try JSONDecoder().decode(Registration.self, from: response)
    }

    public static func upload(_ data: Data, filename: String, token: String,
                              progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> AgentAttachmentReference {
        let registration = try await register(size: data.count, token: token)
        do {
            return try await upload(data, filename: filename, registration: registration, progress: progress)
        } catch {
            await discard(ticket: registration.ticket)
            throw error
        }
    }

    public static func upload(_ data: Data, filename: String, registration result: Registration,
                              progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> AgentAttachmentReference {
        guard data.count <= maximumSize else { throw TransferError.tooLarge }
        let key = SymmetricKey(size: .bits256)
        guard let bytes = try AES.GCM.seal(data, using: key).combined else { throw TransferError.invalid }
        var put = URLRequest(url: result.upload.url)
        put.httpMethod = "PUT"
        put.allHTTPHeaderFields = result.upload.headers
        let reference = AgentAttachmentReference(ticket: result.ticket, key: key.withUnsafeBytes { Data($0) },
                                                 filename: filename, size: data.count)
        let (_, status) = try await URLSession.shared.upload(for: put, from: bytes, delegate: ProgressDelegate(progress))
        try check(status)
        return reference
    }

    /// Publishes a reusable WebP photo for a personal Agent conversation.
    public static func uploadAgentPhoto(_ data: Data, filename: String, token: String) async throws -> AgentPhotoReference {
        try await uploadAgentPhoto(data, filename: filename, token: token, endpoint: endpoint)
    }

    static func uploadAgentPhoto(_ data: Data, filename: String, token: String, endpoint: URL) async throws -> AgentPhotoReference {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              UTType(type)?.conforms(to: .image) == true else { throw TransferError.imageEncodingFailed }
        let prepared = try prepareUpload(data, filename: filename, requiresImage: true)
        let registration = try await register(size: prepared.data.count, token: token, purpose: "agent_photo", endpoint: endpoint)
        guard let seconds = registration.expiresAt, seconds.isFinite else {
            _ = try? await URLSession.shared.data(for: request(ticket: registration.ticket, method: "DELETE", endpoint: endpoint))
            throw TransferError.invalid
        }
        let expiry = Date(timeIntervalSince1970: seconds)
        guard expiry > .now else { throw TransferError.expired }
        let uploaded = try await upload(prepared.data, filename: prepared.filename, registration: registration) { _, _ in }
        return AgentPhotoReference(ticket: uploaded.ticket, key: uploaded.key, filename: uploaded.filename,
                                   size: uploaded.size, expiresAt: expiry)
    }

    public static func downloadAgentPhoto(_ photo: AgentPhotoReference, from signedURL: URL? = nil) async throws -> Data {
        let bytes = try await download(AgentAttachmentReference(photo: photo), from: signedURL)
        guard !photo.isExpired() else { throw TransferError.expired }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.webP.identifier else { throw TransferError.invalid }
        return bytes
    }

    public static func downloadURL(ticket: String) async throws -> URL {
        let (response, status) = try await URLSession.shared.data(for: request(ticket: ticket, method: "GET"))
        try check(status)
        struct Download: Decodable { let url: URL }
        return try JSONDecoder().decode(Download.self, from: response).url
    }

    public static func download(_ ref: AgentAttachmentReference, from signedURL: URL? = nil) async throws -> Data {
        if let expiresAt = ref.expiresAt, expiresAt <= .now { throw TransferError.expired }
        guard (0...maximumSize).contains(ref.size), ref.key.count == 32,
              !ref.filename.isEmpty, ref.filename != ".", ref.filename != "..",
              !ref.filename.contains("/"), !ref.filename.contains("\0") else { throw TransferError.invalid }
        let url: URL
        if let signedURL { url = signedURL } else { url = try await downloadURL(ticket: ref.ticket) }
        let (file, storageStatus) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        try check(storageStatus)
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == ref.size + 28 else { throw TransferError.invalid }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        return try AES.GCM.open(box, using: SymmetricKey(data: ref.key))
    }

    public static func discard(_ ref: AgentAttachmentReference) async {
        await discard(ticket: ref.ticket)
    }

    public static func discard(ticket: String) async {
        _ = try? await URLSession.shared.data(for: request(ticket: ticket, method: "DELETE"))
    }

    private static func request(ticket: String, method: String, endpoint: URL = endpoint) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue(ticket, forHTTPHeaderField: "X-Transfer-Ticket")
        return request
    }

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw TransferError.invalid }
        guard (200..<300).contains(http.statusCode) else { throw TransferError.http(http.statusCode) }
    }

    public enum TransferError: LocalizedError, Equatable {
        case tooLarge, invalid, expired, imageEncodingFailed, http(Int)
        public var errorDescription: String? {
            switch self {
            case .tooLarge: "Choose a file of 25 MB or less."
            case .invalid: "The attachment could not be read."
            case .expired: "Photo expired."
            case .imageEncodingFailed: "The image could not be converted to WebP."
            case .http(let code): "The attachment service returned HTTP \(code)."
            }
        }
    }

    private final class ProgressDelegate: NSObject, URLSessionTaskDelegate {
        let update: @Sendable (Int64, Int64) -> Void
        init(_ update: @escaping @Sendable (Int64, Int64) -> Void) { self.update = update }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            update(totalBytesSent, totalBytesExpectedToSend)
        }
    }
}
