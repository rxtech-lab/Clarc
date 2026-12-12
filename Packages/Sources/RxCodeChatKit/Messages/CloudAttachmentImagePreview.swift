import ImageIO
import RxCodeCore
import SwiftUI

/// Renders a cloud image attachment inside `AgentSinglePhoto` / `AgentImageStack` / `AgentImageGallery`,
/// loading from disk cache or downloading on demand through the host.
public struct CloudAttachmentImagePreview: View {
    @Environment(\.agentImageDisplay) private var display

    private let attachment: CloudMessageAttachment
    private let initialLocalPath: String?
    private let download: () async throws -> URL?
    private let onOpenSingle: ((URL) -> Void)?

    @State private var localURL: URL?
    @State private var image: CGImage?
    @State private var failed = false
    @State private var attempt = 0
    @State private var showsDetail = false

    public init(
        attachment: CloudMessageAttachment,
        initialLocalPath: String? = nil,
        download: @escaping () async throws -> URL?,
        onOpenSingle: ((URL) -> Void)? = nil
    ) {
        self.attachment = attachment
        self.initialLocalPath = initialLocalPath
        self.download = download
        self.onOpenSingle = onOpenSingle
    }

    private var maxPixels: Int { display == .detail ? 3000 : 720 }

    private var resolvedPath: String? {
        if let localURL { return localURL.path }
        if let initialLocalPath, FileManager.default.fileExists(atPath: initialLocalPath) {
            return initialLocalPath
        }
        return nil
    }

    public var body: some View {
        let cachedImage = resolvedPath.flatMap { AgentLocalImageLoader.cached($0, maxPixels: maxPixels) }
        let current = image ?? cachedImage
        Group {
            switch display {
            case .card(let size):
                Button {
                    if let path = resolvedPath {
                        let url = URL(fileURLWithPath: path)
                        if let onOpenSingle {
                            onOpenSingle(url)
                        } else {
                            showsDetail = true
                        }
                    } else if failed {
                        attempt += 1
                    }
                } label: {
                    content(current, fill: true)
                        .frame(width: size.width, height: size.height)
                        .clipShape(.rect(cornerRadius: AgentImageMetrics.cornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            case .thumbnail, .automatic:
                content(current, fill: true)
            case .detail:
                content(current, fill: false)
            }
        }
        .accessibilityLabel(Text(verbatim: attachment.filename))
        .task(id: "\(attachment.id)|\(maxPixels)|\(attempt)") {
            guard current == nil else { return }
            failed = false
            do {
                let targetPath: String?
                if let existing = resolvedPath {
                    targetPath = existing
                } else if let downloaded = try await download() {
                    guard !Task.isCancelled else { return }
                    localURL = downloaded
                    targetPath = downloaded.path
                } else {
                    targetPath = nil
                }
                guard let targetPath else {
                    if !Task.isCancelled { failed = true }
                    return
                }
                let loaded = await AgentLocalImageLoader.load(targetPath, maxPixels: maxPixels)
                guard !Task.isCancelled else { return }
                image = loaded
                failed = loaded == nil
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .sheet(isPresented: $showsDetail) {
            if let path = resolvedPath {
                let info = AttachmentInfo(name: attachment.filename, path: path, type: "image")
                NavigationStack {
                    AgentImageDetail(
                        images: [info],
                        start: 0,
                        onClose: { showsDetail = false }
                    ) { _, detailDisplay in
                        AgentImageContent(attachment: info, display: detailDisplay, imagePreview: nil)
                    }
                    #if os(macOS)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsDetail = false }
                        }
                    }
                    #endif
                }
                #if os(macOS)
                .frame(minWidth: 640, idealWidth: 760, maxWidth: .infinity, minHeight: 520, idealHeight: 640, maxHeight: .infinity)
                #endif
            }
        }
    }

    @ViewBuilder
    private func content(_ image: CGImage?, fill: Bool) -> some View {
        if let image {
            if fill {
                Color.clear
                    .overlay { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                    .clipped()
            } else {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            }
        } else {
            AgentImagePlaceholder(failed: failed)
        }
    }
}
