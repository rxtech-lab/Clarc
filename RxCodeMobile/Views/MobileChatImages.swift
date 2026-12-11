import CryptoKit
import ImageIO
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Shared by the upload preview and the synced outgoing attachment.
struct MobileAgentPhoto: View {
    let image: CGImage

    static func size(of image: CGImage) -> CGSize {
        size(ofPixels: CGSize(width: image.width, height: image.height))
    }

    /// Whole points, so a file and its slightly rounded thumbnail measure the same.
    static func size(ofPixels pixels: CGSize) -> CGSize {
        let scale = min(1, 240 / max(pixels.width, pixels.height, 1))
        return CGSize(width: max(1, (pixels.width * scale).rounded()), height: max(1, (pixels.height * scale).rounded()))
    }

    var body: some View {
        let size = Self.size(of: image)
        Image(decorative: image, scale: 1)
            .resizable()
            .frame(width: size.width, height: size.height)
            .clipShape(.rect(cornerRadius: 20, style: .continuous))
    }
}

/// A photo already on the phone, drawn in the frame the conversation asks for:
/// the fixed card of its orientation, a grid cell or the whole photo.
struct MobileAgentPhotoCard: View {
    @Environment(\.agentImageDisplay) private var display
    let image: CGImage

    var body: some View {
        switch display {
        case .automatic:
            MobileAgentPhoto(image: image)
        case .card(let size):
            photo.frame(width: size.width, height: size.height)
                .clipShape(.rect(cornerRadius: 20, style: .continuous))
        case .thumbnail:
            photo
        case .detail:
            MobileZoomableImage(image: UIImage(cgImage: image), label: "", allowsDoubleTapZoom: true)
        }
    }

    private var photo: some View {
        Color.clear
            .overlay { Image(decorative: image, scale: 1).resizable().scaledToFill() }
            .clipped()
    }
}

/// Changes a row's size in one step. The native list animates rows that resize
/// themselves and ignores SwiftUI transactions, so its layout has to run while
/// UIKit animations are off.
final class MobileRowResizer {
    fileprivate weak var view: UIView?

    func resizeWithoutAnimation(_ change: () -> Void) {
        var list = view?.superview
        while let current = list, !(current is UICollectionView) { list = current.superview }
        UIView.performWithoutAnimation {
            change()
            list?.layoutIfNeeded()
        }
    }
}

struct MobileRowResizerAnchor: UIViewRepresentable {
    let resizer: MobileRowResizer

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { resizer.view = view }
}

struct MobileChatImage: View {
    /// Set by agent conversations: a fixed card, a grid cell or the full photo.
    @Environment(\.agentImageDisplay) private var display
    let state: MobileAppState
    let peer: String
    let session: String
    let messageID: UUID
    let path: String
    let attachmentIndex: Int?
    let usesBubbleStyle: Bool
    /// The encrypted copy of a photo the agent sent, readable without the Mac.
    var transfer: AgentFileTransfer? = nil
    var remotePhoto: AgentPhotoReference? = nil
    @State private var preview: UIImage?
    @State private var error: String?
    @State private var showFullImage = false
    @State private var attempt = 0
    @State private var resizer = MobileRowResizer()
    @State private var expired = false

    // Decoded previews survive cell recycling so revisiting a photo can draw it immediately.
    static let thumbnails: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        // About 20 photos: those on screen plus the ones MobileChatPhotoWarmer decodes ahead.
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    // Keep the row's height even when an older bitmap has been evicted.
    private static let pixelSizes: NSCache<NSURL, NSValue> = {
        let cache = NSCache<NSURL, NSValue>()
        cache.countLimit = 4096
        return cache
    }()

    static func cacheThumbnail(_ image: UIImage, at url: URL) {
        guard let cg = image.cgImage else { return }
        let key = url as NSURL
        thumbnails.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        pixelSizes.setObject(NSValue(cgSize: CGSize(width: cg.width, height: cg.height)), forKey: key)
    }

    /// Reads only the header of a saved photo. The row needs its final height on
    /// the first frame because the native list animates any later size change.
    static func pixelSize(at url: URL) -> CGSize? {
        if let known = pixelSizes.object(forKey: url as NSURL) { return known.cgSizeValue }
        guard let size = ImagePixelSize.read(at: url) else { return nil }
        pixelSizes.setObject(NSValue(cgSize: size), forKey: url as NSURL)
        return size
    }

    /// Decodes a saved photo into the thumbnail cache.
    @discardableResult
    static func decodeThumbnail(at url: URL) async throws -> UIImage {
        if let cached = thumbnails.object(forKey: url as NSURL) { return cached }
        let image = try await Task.detached(priority: .userInitiated) {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 780,
                                            kCGImageSourceShouldCacheImmediately: true]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw AgentAttachmentTransfer.TransferError.invalid
            }
            return UIImage(cgImage: cg)
        }.value
        cacheThumbnail(image, at: url)
        return image
    }

    /// Reads the stored copy of a file the agent sent. It stays in storage
    /// until it expires, so it is not discarded after reading.
    static func downloadSentCopy(_ transfer: AgentFileTransfer?) async throws -> Data {
        guard let transfer, transfer.expiresAt.map({ $0 > .now }) ?? true else { throw AgentAttachmentTransfer.TransferError.invalid }
        return try await AgentAttachmentTransfer.download(AgentAttachmentReference(
            ticket: transfer.ticket, key: transfer.key, filename: transfer.filename, size: transfer.size
        ))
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

    var file: URL {
        if let uploadedURL, FileManager.default.fileExists(atPath: uploadedURL.path) { return uploadedURL }
        return downloadedURL
    }

    var downloadedURL: URL {
        let digest = SHA256.hash(data: Data("\(peer)/\(session)/\(messageID)/\(path)".utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        let directory = remotePhoto == nil ? "ChatImages" : "AgentPhotos"
        return URL.cachesDirectory.appending(path: "\(directory)/\(key)")
    }

    var body: some View {
        Group {
            if expired || remotePhoto?.isExpired() == true {
                Label("Photo expired", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("agent-photo-expired")
            } else {
                switch display {
                case .automatic: automaticBody
                case .card(let size): cardBody(size)
                case .thumbnail: thumbnailBody
                case .detail: detailBody
                }
            }
        }
        .transaction { $0.animation = nil }
        .task(id: attempt) { await load() }
        .task(id: remotePhoto?.expiresAt) {
            guard let remotePhoto else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, remotePhoto.expiresAt.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                expireRemotePhoto()
            } catch { return }
        }
        .fullScreenCover(isPresented: $showFullImage) {
            MobileChatPhotoViewer(file: file, title: (path as NSString).lastPathComponent,
                                  thumbnail: preview ?? cachedThumbnail)
        }
    }

    /// Exactly the card's size before, during and after loading, so the row
    /// never changes height when the photo arrives.
    private func cardBody(_ size: CGSize) -> some View {
        Group {
            if let preview = preview ?? cachedThumbnail {
                Button {
                    MobileHaptics.buttonTap()
                    showFullImage = true
                } label: {
                    Color.clear
                        .overlay { Image(uiImage: preview).resizable().scaledToFill() }
                        .clipped()
                }
                .buttonStyle(.plain)
                .accessibilityLabel((path as NSString).lastPathComponent)
                .accessibilityIdentifier("agent-image-card")
            } else if let error {
                Button { attempt += 1 } label: {
                    MobileChatImagePlaceholder(cornerRadius: 20, failure: error)
                }
                .buttonStyle(.plain)
            } else {
                MobileChatImagePlaceholder(cornerRadius: 20)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
    }

    /// Fills the grid cell it is placed in; the gallery handles taps.
    private var thumbnailBody: some View {
        Group {
            if let preview = preview ?? cachedThumbnail {
                Color.clear
                    .overlay { Image(uiImage: preview).resizable().scaledToFill() }
                    .clipped()
            } else if let error {
                Button { attempt += 1 } label: {
                    MobileChatImagePlaceholder(cornerRadius: 0, failure: error)
                }
                .buttonStyle(.plain)
            } else {
                MobileChatImagePlaceholder(cornerRadius: 0)
            }
        }
        .accessibilityLabel((path as NSString).lastPathComponent)
    }

    /// The whole photo, zoomable, for the gallery's detail page.
    @ViewBuilder private var detailBody: some View {
        if let preview = preview ?? cachedThumbnail {
            MobileChatDetailPhoto(file: file, title: (path as NSString).lastPathComponent, thumbnail: preview)
        } else if let error {
            Button { attempt += 1 } label: { Label(error, systemImage: "arrow.clockwise") }
                .font(.callout)
                .foregroundStyle(.white)
        } else {
            ProgressView().tint(.white)
        }
    }

    private var automaticBody: some View {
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
                .accessibilityIdentifier(remotePhoto == nil ? "" : "agent-sent-photo")
            } else if let error {
                Button { attempt += 1 } label: { Label(error, systemImage: "arrow.clockwise") }
                    .font(.caption)
            } else if let pixels = Self.pixelSize(at: file) {
                Group {
                    if usesBubbleStyle {
                        let size = MobileAgentPhoto.size(ofPixels: pixels)
                        MobileChatImagePlaceholder(cornerRadius: 20)
                            .frame(width: size.width, height: size.height)
                    } else {
                        MobileChatImagePlaceholder(cornerRadius: 12)
                            .aspectRatio(pixels.width / pixels.height, contentMode: .fit)
                            .frame(maxWidth: 260, maxHeight: 240)
                    }
                }
            } else {
                // The size is unknown until the download finishes.
                MobileChatImagePlaceholder(cornerRadius: usesBubbleStyle ? 20 : 12)
                    .frame(width: 240, height: 150)
                    .background { MobileRowResizerAnchor(resizer: resizer).accessibilityHidden(true) }
            }
        }
    }

    private func load() async {
        error = nil
        guard !expired, remotePhoto?.isExpired() != true else { return }
        let url = file
        if let cached = Self.thumbnails.object(forKey: url as NSURL),
           FileManager.default.fileExists(atPath: url.path) {
            preview = cached
            return
        }
        // A saved photo already has its space reserved; a download doesn't.
        let needsDownload = !FileManager.default.fileExists(atPath: url.path)
        do {
            if needsDownload {
                guard state.pairedDesktopPubkey == peer else { throw URLError(.networkConnectionLost) }
                let bytes = try await download()
                guard !Task.isCancelled, state.pairedDesktopPubkey == peer, !expired,
                      remotePhoto?.isExpired() != true else { return }
                let dataOptions: Data.WritingOptions = remotePhoto == nil ? .atomic : [.atomic, .completeFileProtection]
                try await Task.detached(priority: .utility) {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try bytes.write(to: url, options: dataOptions)
                }.value
            }
            let image = try await Self.decodeThumbnail(at: url)
            guard !Task.isCancelled, !expired, remotePhoto?.isExpired() != true else { return }
            // Agent conversation photos keep a fixed frame, so only the
            // automatic layout resizes its row.
            if needsDownload, display == .automatic {
                resizer.resizeWithoutAnimation { preview = image }
            } else {
                preview = image
            }
        } catch AgentAttachmentTransfer.TransferError.expired, AgentAttachmentTransfer.TransferError.http(410) {
            if !Task.isCancelled { expireRemotePhoto() }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func download() async throws -> Data {
        if let remotePhoto {
            #if DEBUG
            if let fixture = UITestSupport.agentPhotoFixtureURL {
                return try await AgentAttachmentTransfer.downloadAgentPhoto(remotePhoto, from: fixture)
            }
            #endif
            return try await AgentAttachmentTransfer.downloadAgentPhoto(remotePhoto)
        }
        if let sent = try? await Self.downloadSentCopy(transfer) { return sent }
        let result = try await state.performAgentRequest(.init(operation: .fetchChatImage,
            chatImage: .init(sessionID: session, messageID: messageID, path: path)), timeout: .seconds(150))
        guard let reference = result.attachment else { throw AgentAttachmentTransfer.TransferError.invalid }
        defer {
            if reference.expiresAt == nil { Task { await AgentAttachmentTransfer.discard(reference) } }
        }
        return try await AgentAttachmentTransfer.download(reference)
    }

    private func expireRemotePhoto() {
        expired = true
        showFullImage = false
        preview = nil
        if remotePhoto != nil {
            let url = downloadedURL
            Self.thumbnails.removeObject(forKey: url as NSURL)
            Self.pixelSizes.removeObject(forKey: url as NSURL)
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }
        }
    }
}

/// Decodes saved photos on either side of the one that last appeared, so they
/// are ready to draw when they scroll into view. Never downloads.
final class MobileChatPhotoWarmer {
    private static let reach = 6
    private var photos: [MobileChatImage] = []
    private var anchor: UUID?
    private var task: Task<Void, Never>?

    func update(_ photos: [MobileChatImage]) {
        self.photos = photos
        warm(around: anchor)
    }

    /// Starts from the newest photo until one has appeared.
    func warm(around messageID: UUID?) {
        anchor = messageID
        guard !photos.isEmpty else { return }
        let center = photos.lastIndex { $0.messageID == messageID } ?? photos.count - 1
        let nearby = photos.indices
            .filter { abs($0 - center) <= Self.reach }
            .sorted { abs($0 - center) < abs($1 - center) }
            .map { photos[$0].file }
        task?.cancel()
        task = Task {
            for url in nearby {
                guard !Task.isCancelled else { return }
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                _ = try? await MobileChatImage.decodeThumbnail(at: url)
            }
        }
    }
}

private struct MobileChatImagePlaceholder: View {
    let cornerRadius: CGFloat
    /// Shown instead of the loading state, with a retry hint.
    var failure: String? = nil

    var body: some View {
        if let failure {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(Color.secondary.opacity(0.12))
                .overlay {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 18, weight: .semibold))
                        Text(failure)
                            .font(.caption2)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                    }
                    .foregroundStyle(.secondary)
                    .padding(10)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(failure)
                .accessibilityHint("Tries again")
        } else {
            loading
        }
    }

    private var loading: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(Color.accentColor.opacity(0.06).gradient)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(.tint.opacity(0.16))
            }
            .overlay {
                ViewThatFits {
                    VStack(spacing: 12) {
                        Image(systemName: "photo")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.tint)
                            .frame(width: 50, height: 50)
                            .background(.tint.opacity(0.10), in: .rect(cornerRadius: 15))
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading image…")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .padding(8)
                    ProgressView().controlSize(.small).padding(4)
                    Color.clear
                }
                .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading image…")
            .accessibilityIdentifier("agent-image-loading")
    }
}

/// One page of the gallery's detail view: the thumbnail at once, then the
/// original photo, pinch to zoom.
private struct MobileChatDetailPhoto: View {
    let file: URL
    let title: String
    let thumbnail: UIImage
    @State private var original: UIImage?

    var body: some View {
        MobileZoomableImage(image: original ?? thumbnail, label: title, allowsDoubleTapZoom: true)
            .task(id: file) {
                let url = file
                let image = await Task.detached(priority: .userInitiated) {
                    UIImage(contentsOfFile: url.path)
                }.value
                if !Task.isCancelled { original = image }
            }
    }
}

private struct MobileChatPhotoViewer: View {
    let file: URL
    let title: String
    let thumbnail: UIImage?
    @Environment(\.dismiss) private var dismiss
    @State private var original: UIImage?

    var body: some View {
        ZStack {
            Color.black
            if let image = original ?? thumbnail {
                MobileZoomableImage(image: image, label: title, allowsDoubleTapZoom: true)
            }
        }
        .ignoresSafeArea(.container, edges: .vertical)
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) {
            HStack {
                Text(verbatim: title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .glassEffect(in: .capsule)
                Spacer()
                Button("Done", systemImage: "xmark") {
                    MobileHaptics.buttonTap()
                    dismiss()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .controlSize(.large)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .task(id: file) {
            let url = file
            let image = await Task.detached(priority: .userInitiated) {
                UIImage(contentsOfFile: url.path)
            }.value
            if !Task.isCancelled { original = image }
        }
    }
}
