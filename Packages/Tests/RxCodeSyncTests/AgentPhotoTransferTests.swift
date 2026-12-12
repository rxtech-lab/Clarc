import CryptoKit
import Foundation
import ImageIO
import Network
import os
import RxCodeCore
import Testing
import UniformTypeIdentifiers
@testable import RxCodeSync

struct AgentPhotoTransferTests {
    @Test("Agent photo registration and presigned PUT upload encrypted WebP", .timeLimit(.minutes(1)))
    func uploadPhoto() async throws {
        let context = try #require(CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
        let image = try #require(context.makeImage())
        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let storage = try await PhotoStorage()
        defer { storage.stop() }
        let photo = try await AgentAttachmentTransfer.uploadAgentPhoto(
            png as Data, filename: "Fixture.png", token: "synthetic-auth", endpoint: storage.url
        )
        #expect(photo.filename == "Fixture.webp")
        #expect(photo.expiresAt == storage.expiry)
        #expect(photo.ticket == "fixture-agent-photo")
        let bytes = try await AgentAttachmentTransfer.downloadAgentPhoto(photo, from: storage.url)
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.webP.identifier)
        #expect(bytes != png as Data)
    }

    @Test("Attachment registration accepts Flowcy dates and remains compatible with paired clients")
    func registrationExpiry() throws {
        let decoder = JSONDecoder()
        let isoDate = Data(#"{"ticket":"fixture","upload":{"url":"https://example.com/upload","headers":{}},"expiresAt":"2026-12-20T12:34:56.123Z"}"#.utf8)
        let registration = try decoder.decode(AgentAttachmentTransfer.Registration.self, from: isoDate)
        let seconds = try #require(registration.expiresAt)
        #expect(abs(seconds - 1_797_770_096.123) < 0.001)

        struct LegacyExpiry: Decodable { let expiresAt: TimeInterval }
        let encoded = try JSONEncoder().encode(registration)
        #expect(try decoder.decode(LegacyExpiry.self, from: encoded).expiresAt == seconds)
        #expect(try decoder.decode(AgentAttachmentTransfer.Registration.self, from: encoded).expiresAt == seconds)

        let withoutExpiry = Data(#"{"ticket":"fixture","upload":{"url":"https://example.com/upload","headers":{}}}"#.utf8)
        #expect(try decoder.decode(AgentAttachmentTransfer.Registration.self, from: withoutExpiry).expiresAt == nil)
    }

    @Test("Encrypted photo metadata survives session updates and old attachment JSON still decodes")
    func interoperablePhotoMetadata() throws {
        let reference = AgentPhotoReference(ticket: "fixture", key: Data(repeating: 17, count: 32),
                                            filename: "Fixture.webp", size: 128, expiresAt: .distantFuture)
        let message = ChatMessage(role: .assistant, agentPhoto: reference)
        let event = Payload.sessionUpdate(.init(sessionID: "agent-thread", kind: .messageAppended, message: message))
        let encoded = try JSONEncoder().encode(event)
        guard case .sessionUpdate(let update) = try JSONDecoder().decode(Payload.self, from: encoded) else {
            Issue.record("Expected a session update")
            return
        }
        #expect(update.message == message)
        #expect(update.message?.attachmentPaths.isEmpty == true)
        let legacy = Data(#"{"ticket":"legacy","key":"AQ==","filename":"legacy.png","size":1}"#.utf8)
        #expect(try JSONDecoder().decode(AgentAttachmentReference.self, from: legacy).expiresAt == nil)
    }

    @Test("Expired photo is denied before making a storage request")
    func expiredPhoto() async {
        let reference = AgentPhotoReference(ticket: "expired", key: Data(repeating: 17, count: 32),
                                            filename: "Fixture.webp", size: 128, expiresAt: .distantPast)
        await #expect(throws: AgentAttachmentTransfer.TransferError.expired) {
            _ = try await AgentAttachmentTransfer.downloadAgentPhoto(reference)
        }
    }
}

/// A minimal loopback registration and presigned object fixture. It asserts
/// the live request shape and transfers the exact bytes from PUT into GET.
private final class PhotoStorage: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "rxcode-test-agent-photo-storage")
    private let encryptedObject = OSAllocatedUnfairLock<Data?>(initialState: nil)
    let expiry = Date(timeIntervalSince1970: ceil(Date.now.timeIntervalSince1970) + 7 * 24 * 60 * 60)
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/photo")! }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        let readiness = AsyncThrowingStream<Void, Error>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                readiness.continuation.yield(())
                readiness.continuation.finish()
            case .failed(let error): readiness.continuation.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self, queue] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: queue)
            receive(connection, buffered: Data())
        }
        listener.start(queue: queue)
        var iterator = readiness.stream.makeAsyncIterator()
        _ = try await iterator.next()
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, complete, error in
            guard let data, error == nil else { connection.cancel(); return }
            let bytes = buffered + data
            guard let separator = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if !complete { receive(connection, buffered: bytes) } else { connection.cancel() }
                return
            }
            let header = String(decoding: bytes[..<separator.lowerBound], as: UTF8.self)
            let length = header.components(separatedBy: "\r\n").compactMap { line -> Int? in
                guard line.lowercased().hasPrefix("content-length:") else { return nil }
                return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
            }.first ?? 0
            let body = bytes.suffix(from: separator.upperBound)
            guard body.count >= length else {
                if !complete { receive(connection, buffered: bytes) } else { connection.cancel() }
                return
            }
            let response = response(to: header, body: Data(body.prefix(length)))
            let status = response == nil ? "400 Bad Request" : "200 OK"
            let payload = response ?? Data()
            let headers = "HTTP/1.1 \(status)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(headers.utf8) + payload, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func response(to header: String, body: Data) -> Data? {
        if header.hasPrefix("POST /photo"), header.lowercased().contains("authorization: bearer synthetic-auth"),
           let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           request["purpose"] as? String == "agent_photo", let size = request["size"] as? Int, size > 28 {
            return try? JSONSerialization.data(withJSONObject: [
                "ticket": "fixture-agent-photo",
                "expiresAt": expiry.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                "upload": ["url": url.absoluteString, "headers": ["X-Test-Encrypted-Length": String(size)]]
            ])
        }
        if header.hasPrefix("PUT /photo"),
           header.lowercased().contains("x-test-encrypted-length: \(body.count)"),
           body.count > 28, !body.starts(with: Data("RIFF".utf8)) {
            encryptedObject.withLock { $0 = body }
            return Data()
        }
        if header.hasPrefix("GET /photo") { return encryptedObject.withLock { $0 } }
        return nil
    }
}
