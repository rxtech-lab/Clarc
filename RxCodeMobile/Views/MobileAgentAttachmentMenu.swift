import ImageIO
import PhotosUI
import UniformTypeIdentifiers
import RxCodeCore
import RxCodeSync
import SwiftUI

@MainActor @Observable
final class MobileAgentAttachmentDraft {
    nonisolated final class File: Sendable, Identifiable {
        let id = UUID()
        let name: String
        let url: URL
        let byteCount: Int
        let thumbnail: CGImage?

        init(name: String, data: Data, requiresImage: Bool = false, thumbnail: CGImage? = nil) throws {
            let prepared = try AgentAttachmentTransfer.prepareUpload(data, filename: name, requiresImage: requiresImage)
            self.name = prepared.filename
            byteCount = prepared.data.count
            url = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
            try prepared.data.write(to: url, options: .atomic)
            self.thumbnail = prepared.isImage ? thumbnail ?? Self.makeThumbnail(from: prepared.data) : nil
        }

        var encryptedByteCount: Int64 { Int64(byteCount) + 28 }

        @MainActor
        func dataForUpload(peer: String, messageID: UUID, index: Int) async throws -> Data {
            let data = try await Task.detached { try Data(contentsOf: self.url, options: .mappedIfSafe) }.value
            if let thumbnail {
                let cache = MobileChatImage.uploadedFile(peer: peer, id: messageID, index: index)
                MobileChatImage.cacheThumbnail(UIImage(cgImage: thumbnail), at: cache)
                await Task.detached(priority: .utility) {
                    try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? FileManager.default.copyItem(at: self.url, to: cache)
                }.value
            }
            return data
        }

        static func makeThumbnail(from data: Data) -> CGImage? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? != UTType.pdf.identifier else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 540,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    nonisolated struct Preparation: Identifiable {
        let id = UUID()
        let name: String
        var requiresImage = false
        var thumbnail: CGImage?
        var progress = 0.0

        var showsImage: Bool {
            let ext = (name as NSString).pathExtension.lowercased()
            return requiresImage || thumbnail != nil || AttachmentFactory.imageExtensions.contains(ext)
                || UTType(filenameExtension: ext)?.conforms(to: .image) == true
        }
    }

    /// A message whose files left the composer but have not reached the Mac.
    @Observable final class PendingSend: Identifiable {
        enum Phase: Equatable { case uploading, sending, delivered, failed(String) }
        var id = UUID()
        let files: [File]
        /// What the agent receives, including any reply markup.
        let caption: String
        let agent: AgentHubAgent
        let referencedProjectIDs: [UUID]?
        let referencedCloudProjectIDs: [String]?
        var progress: Double = 0
        var phase: Phase = .uploading
        var sentAt = Date()

        init(
            files: [File], caption: String, agent: AgentHubAgent,
            referencedProjectIDs: [UUID], referencedCloudProjectIDs: [String]
        ) {
            self.files = files
            self.caption = caption
            self.agent = agent
            self.referencedProjectIDs = referencedProjectIDs.isEmpty ? nil : referencedProjectIDs
            self.referencedCloudProjectIDs = referencedCloudProjectIDs.isEmpty ? nil : referencedCloudProjectIDs
        }
    }

    var files: [File] = []
    private(set) var preparing: [Preparation] = []
    var error: String?
    private(set) var pending: PendingSend?
    var isPreparing: Bool { !preparing.isEmpty }
    var hasAttachments: Bool { !files.isEmpty || isPreparing }
    var canAddAttachments: Bool { !isPreparing && (pending == nil || pending?.phase == .delivered) }

    func pastePhotos(from itemProviders: [NSItemProvider]) async {
        guard canAddAttachments else { return }
        let photos = itemProviders.compactMap { provider -> (NSItemProvider, UTType)? in
            guard let type = provider.registeredTypeIdentifiers.compactMap(UTType.init)
                .first(where: { $0.conforms(to: .image) }) else { return nil }
            return (provider, type)
        }
        let selections = photos.map { _, type in
            Preparation(name: "Photo." + (type.preferredFilenameExtension ?? "jpg"), requiresImage: true)
        }
        guard !selections.isEmpty else { return }
        MobileHaptics.buttonTap()
        await prepare(selections) { index in
            let (provider, type) = photos[index]
            return try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                    if let data {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: error ?? AgentAttachmentTransfer.TransferError.invalid)
                    }
                }
            }
        }
    }

    func prepare(_ selections: [Preparation], load: (Int) async throws -> Data) async {
        guard !isPreparing, !selections.isEmpty else { return }
        preparing = selections
        defer { preparing = [] }
        do {
            var additions: [File] = []
            for (index, selection) in selections.enumerated() {
                let data = try await load(index)
                let thumbnail = await Task.detached(priority: .userInitiated) {
                    File.makeThumbnail(from: data)
                }.value
                preparing[index].thumbnail = thumbnail
                // The bar shows the two preparation stages: reading and encoding.
                preparing[index].progress = 0.5
                let file = try await Task.detached(priority: .userInitiated) {
                    try File(name: selection.name, data: data, requiresImage: selection.requiresImage, thumbnail: thumbnail)
                }.value
                preparing[index].thumbnail = file.thumbnail
                preparing[index].progress = 1
                additions.append(file)
            }
            files.append(contentsOf: additions)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func send(
        caption: String,
        to agent: AgentHubAgent,
        referencedProjectIDs: [UUID] = [],
        referencedCloudProjectIDs: [String] = [],
        in state: MobileAppState
    ) async throws -> String? {
        if pending?.phase == .delivered { pending = nil }
        guard !files.isEmpty, !isPreparing, pending == nil else { throw AgentAttachmentTransfer.TransferError.invalid }
        pending = PendingSend(
            files: files, caption: caption, agent: agent,
            referencedProjectIDs: referencedProjectIDs, referencedCloudProjectIDs: referencedCloudProjectIDs
        )
        files.removeAll()
        return try await deliver(in: state)
    }

    /// Sends the undelivered message again.
    @discardableResult
    func retryPending(in state: MobileAppState) async throws -> String? {
        guard case .failed = pending?.phase else { throw AgentAttachmentTransfer.TransferError.invalid }
        pending?.id = UUID()
        pending?.sentAt = .now
        pending?.progress = 0
        pending?.phase = .uploading
        return try await deliver(in: state)
    }

    /// Drops the undelivered message, or a delivered one once the Mac's copy
    /// has reached the transcript.
    func clearPending(id: PendingSend.ID? = nil) {
        guard let pending, id == nil || pending.id == id else { return }
        self.pending = nil
    }

    private func deliver(in state: MobileAppState) async throws -> String? {
        guard let message = pending else { throw AgentAttachmentTransfer.TransferError.invalid }
        let id = message.id
        let peer = state.pairedDesktopPubkey
        var refs: [AgentAttachmentReference] = []
        do {
            guard let token = await RxAuthService.shared.accessToken() else {
                throw MobileAgentRequestError.failed("Sign in to Flowcy to send attachments.")
            }
            let total = message.files.reduce(Int64(0)) { $0 + $1.encryptedByteCount }
            var uploaded: Int64 = 0
            for (index, file) in message.files.enumerated() {
                guard state.pairedDesktopPubkey == peer else { throw URLError(.networkConnectionLost) }
                let data = try await file.dataForUpload(peer: peer, messageID: id, index: index)
                let offset = uploaded
                let ref = try await AgentAttachmentTransfer.upload(data, filename: file.name, token: token) { sent, _ in
                    Task { @MainActor in
                        guard self.pending?.id == id, self.pending?.phase == .uploading else { return }
                        let fraction = Double(offset + sent) / Double(max(total, 1))
                        let progress = max(self.pending?.progress ?? 0, min(fraction, 1))
                        self.pending?.progress = progress
                    }
                }
                refs.append(ref)
                uploaded += file.encryptedByteCount
                if pending?.id == id { pending?.progress = Double(uploaded) / Double(max(total, 1)) }
            }
            guard state.pairedDesktopPubkey == peer else { throw URLError(.networkConnectionLost) }
            if pending?.id == id {
                pending?.progress = 1
                pending?.phase = .sending
            }
            // Keep single-file sends compatible with earlier paired desktops.
            let request = AgentRequestPayload(clientRequestID: id, operation: .sendAttachment, agentID: message.agent.id, text: message.caption,
                attachment: refs.count == 1 ? refs[0] : nil, attachments: refs.count > 1 ? refs : nil,
                referencedProjectIDs: message.referencedProjectIDs, referencedCloudProjectIDs: message.referencedCloudProjectIDs)
            let result = try await state.performAgentRequest(request, timeout: .seconds(150))
            MobileHaptics.connected()
            if pending?.id == id {
                pending?.phase = .delivered
                // Older desktops assign their own transcript ID.
                if result.messageID == nil {
                    Task {
                        try? await Task.sleep(for: .seconds(4))
                        self.clearPending(id: id)
                    }
                }
            }
            return result.sessionID
        } catch {
            for ref in refs { await AgentAttachmentTransfer.discard(ref) }
            if pending?.id == id {
                withAnimation(.easeOut(duration: 0.2)) { pending?.phase = .failed(error.localizedDescription) }
            }
            MobileHaptics.connectionError()
            throw error
        }
    }
}

struct MobileAgentAttachmentMenu: View {
    let draft: MobileAgentAttachmentDraft
    @State private var pickingFile = false
    @State private var pickingPhoto = false

    var body: some View {
        Menu {
            Button("Choose File", systemImage: "folder") {
                MobileHaptics.buttonTap()
                pickingFile = true
            }
            Button("Choose Photos", systemImage: "photo") {
                MobileHaptics.buttonTap()
                pickingPhoto = true
            }
            if !draft.files.isEmpty {
                Button("Remove All Attachments", systemImage: "xmark", role: .destructive) {
                    MobileHaptics.buttonTap()
                    draft.files.removeAll()
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.primary)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .disabled(!draft.canAddAttachments)
        .accessibilityLabel("Attach File or Photo")
        .accessibilityValue(draft.files.map(\.name).joined(separator: ", "))
        .accessibilityIdentifier("agent-composer-attachment")
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                Task {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    await draft.prepare([.init(name: url.lastPathComponent)]) { _ in
                        try await Task.detached(priority: .userInitiated) {
                            try Data(contentsOf: url, options: .mappedIfSafe)
                        }.value
                    }
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { draft.error = error.localizedDescription }
            }
        }
        .modifier(MobileDraftPhotoPicker(isPresented: $pickingPhoto, draft: draft))
    }
}

struct MobileDraftPhotoPicker: ViewModifier {
    @Binding var isPresented: Bool
    let draft: MobileAgentAttachmentDraft
    @State private var photos: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $isPresented, selection: $photos, selectionBehavior: .ordered, matching: .images)
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                let selections = items.map { item in
                    let name = "Photo." + (item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg")
                    return MobileAgentAttachmentDraft.Preparation(name: name, requiresImage: true)
                }
                Task {
                    await draft.prepare(selections) { index in
                        guard let data = try await items[index].loadTransferable(type: Data.self) else {
                            throw AgentAttachmentTransfer.TransferError.invalid
                        }
                        return data
                    }
                }
            }
    }
}

/// A single row of attachments sits inside the composer above the caption.
struct MobileAttachmentComposerContent<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let draft: MobileAgentAttachmentDraft?
    @ViewBuilder let content: () -> Content

    private var previewWidth: CGFloat { horizontalSizeClass == .compact ? 136 : 180 }
    private var previewHeight: CGFloat { verticalSizeClass == .compact ? 60 : 112 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let draft, draft.hasAttachments {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(draft.files) { file in
                            ZStack(alignment: .topTrailing) {
                                if let image = file.thumbnail {
                                    imagePreview(image, name: file.name)
                                        .accessibilityIdentifier("agent-attachment-preview")
                                } else {
                                    documentPreview(file.name)
                                }
                                Button {
                                    MobileHaptics.buttonTap()
                                    draft.files.removeAll { $0.id == file.id }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 22, height: 22)
                                        .background(.black.opacity(0.7), in: .circle)
                                        .padding(4)
                                        .frame(width: 44, height: 44, alignment: .topTrailing)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove Attachment")
                                .accessibilityIdentifier("remove-attachment-preview")
                            }
                        }
                        ForEach(draft.preparing) { item in
                            if item.showsImage {
                                imagePreview(item.thumbnail, name: item.name, isPreparing: item.progress < 1)
                            } else {
                                documentPreview(item.name)
                                    .overlay(alignment: .top) {
                                        if item.progress < 1 { preparationBar(item.progress) }
                                    }
                                    .clipShape(.rect(cornerRadius: 12))
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .contentMargins(.horizontal, 6, for: .scrollContent)
                .scrollIndicators(.hidden)
                Divider().padding(.horizontal, 8)
            }
            content().padding(.leading, 12)
        }
    }

    private func imagePreview(_ image: CGImage?, name: String, isPreparing: Bool = false) -> some View {
        Group {
            if let image {
                let size = CGSize(width: image.width, height: image.height)
                let scale = min(previewWidth / size.width, previewHeight / size.height)
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: size.width * scale, height: size.height * scale)
                    .blur(radius: isPreparing ? 6 : 0)
                    .frame(minWidth: isPreparing ? 64 : 44, minHeight: 44)
            } else {
                Image(systemName: "photo")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 112, height: min(86, previewHeight))
            }
        }
        .background(.quaternary)
        .accessibilityHidden(false)
        .accessibilityLabel(name)
        .overlay {
            if isPreparing {
                ZStack {
                    if image != nil {
                        Color.black.opacity(0.16)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .padding(8)
                        .background(.black.opacity(0.55), in: .circle)
                        .accessibilityLabel("Preparing attachment")
                        .accessibilityIdentifier("agent-attachment-preparation-progress")
                }
            }
        }
        .clipShape(.rect(cornerRadius: 12))
    }

    private func documentPreview(_ name: String) -> some View {
        Label(name, systemImage: "doc")
            .lineLimit(2)
            .truncationMode(.middle)
            .padding(.leading, 12)
            .padding(.trailing, 44)
            .frame(maxWidth: previewWidth, minHeight: 50, maxHeight: previewHeight, alignment: .leading)
            .background(.quaternary, in: .rect(cornerRadius: 12))
    }

    private func preparationBar(_ progress: Double) -> some View {
        ProgressView(value: progress)
            .progressViewStyle(.linear)
            .tint(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.black.opacity(0.55))
            .accessibilityLabel("Preparing attachment")
            .accessibilityIdentifier("agent-attachment-preparation-progress")
    }
}

extension View {
    func mobileAttachmentFeedback(_ draft: MobileAgentAttachmentDraft) -> some View {
        alert("Attachment", isPresented: Binding(get: { draft.error != nil }, set: { if !$0 { draft.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(draft.error ?? "") }
    }
}
