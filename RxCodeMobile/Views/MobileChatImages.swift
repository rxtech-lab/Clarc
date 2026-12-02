import CryptoKit
import ImageIO
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Shared by the upload preview and the synced outgoing attachment.
struct MobileAgentPhoto: View {
    let image: CGImage

    static func size(of image: CGImage) -> CGSize {
        let scale = min(1, 240 / CGFloat(max(image.width, image.height)))
        return CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
    }

    var body: some View {
        let size = Self.size(of: image)
        Image(decorative: image, scale: 1)
            .resizable()
            .frame(width: size.width, height: size.height)
            .clipShape(.rect(cornerRadius: 20, style: .continuous))
    }
}

struct MobileChatImage: View {
    let state: MobileAppState
    let peer: String
    let session: String
    let messageID: UUID
    let path: String
    let attachmentIndex: Int?
    let usesBubbleStyle: Bool
    @State private var preview: UIImage?
    @State private var error: String?
    @State private var showFullImage = false
    @State private var attempt = 0

    // Decoded previews survive cell recycling so revisiting a photo can draw it immediately.
    static let thumbnails: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    // Keep the row's height even when an older bitmap has been evicted.
    private static let bubbleSizes: NSCache<NSURL, NSValue> = {
        let cache = NSCache<NSURL, NSValue>()
        cache.countLimit = 4096
        return cache
    }()

    static func cacheThumbnail(_ image: UIImage, at url: URL) {
        guard let cg = image.cgImage else { return }
        let key = url as NSURL
        thumbnails.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        bubbleSizes.setObject(NSValue(cgSize: MobileAgentPhoto.size(of: cg)), forKey: key)
    }

    private var uploadedURL: URL? {
        attachmentIndex.map { Self.uploadedFile(peer: peer, id: messageID, index: $0) }
    }

    private var cachedThumbnail: UIImage? {
        if let uploadedURL, let image = Self.thumbnails.object(forKey: uploadedURL as NSURL) { return image }
        return Self.thumbnails.object(forKey: downloadedURL as NSURL)
    }

    nonisolated static func uploadedFile(peer: String, id: UUID, index: Int) -> URL {
        let digest = SHA256.hash(data: Data(peer.utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        return URL.cachesDirectory.appending(path: "ChatImages/Uploads/\(key)/\(id)/\(index)")
    }

    private var file: URL {
        if let uploadedURL, FileManager.default.fileExists(atPath: uploadedURL.path) { return uploadedURL }
        return downloadedURL
    }

    var downloadedURL: URL {
        let digest = SHA256.hash(data: Data("\(peer)/\(session)/\(messageID)/\(path)".utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        return URL.cachesDirectory.appending(path: "ChatImages/\(key)")
    }

    var body: some View {
        Group {
            if let preview = preview ?? cachedThumbnail {
                Button {
                    MobileHaptics.buttonTap()
                    showFullImage = true
                } label: {
                    if usesBubbleStyle, let cg = preview.cgImage {
                        MobileAgentPhoto(image: cg)
                    } else {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxWidth: 260, maxHeight: 240)
                            .clipShape(.rect(cornerRadius: 12))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel((path as NSString).lastPathComponent)
            } else if let error {
                Button { attempt += 1 } label: { Label(error, systemImage: "arrow.clockwise") }
                    .font(.caption)
            } else if usesBubbleStyle, let size = Self.bubbleSizes.object(forKey: file as NSURL)?.cgSize {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.quaternary)
                    .frame(width: size.width, height: size.height)
                    .accessibilityLabel("Loading image…")
            } else {
                ProgressView("Loading image…")
            }
        }
        .transaction { $0.animation = nil }
        .task(id: attempt) { await load() }
        .sheet(isPresented: $showFullImage) {
            NavigationStack {
                if let image = UIImage(contentsOfFile: file.path) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .navigationTitle((path as NSString).lastPathComponent)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Done") { showFullImage = false } }
                }
            }
        }
    }

    private func load() async {
        error = nil
        let url = file
        if let cached = Self.thumbnails.object(forKey: url as NSURL),
           FileManager.default.fileExists(atPath: url.path) {
            preview = cached
            return
        }
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                guard state.pairedDesktopPubkey == peer else { throw URLError(.networkConnectionLost) }
                let result = try await state.performAgentRequest(.init(operation: .fetchChatImage,
                    chatImage: .init(sessionID: session, messageID: messageID, path: path)), timeout: .seconds(150))
                guard let ref = result.attachment else { throw AgentAttachmentTransfer.TransferError.invalid }
                defer { Task { await AgentAttachmentTransfer.discard(ref) } }
                let bytes = try await AgentAttachmentTransfer.download(ref)
                try await Task.detached(priority: .utility) {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try bytes.write(to: url, options: .atomic)
                }.value
            }
            let image = try await Task.detached(priority: .utility) {
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                kCGImageSourceCreateThumbnailWithTransform: true,
                                                kCGImageSourceThumbnailMaxPixelSize: 780]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    throw AgentAttachmentTransfer.TransferError.invalid
                }
                return UIImage(cgImage: cg)
            }.value
            Self.cacheThumbnail(image, at: url)
            guard !Task.isCancelled else { return }
            preview = image
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
