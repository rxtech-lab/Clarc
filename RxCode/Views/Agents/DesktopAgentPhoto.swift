import AppKit
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct DesktopAgentPhotoRendering: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.chatAgentPhotoRenderer, { _, photo in
            AnyView(DesktopAgentPhoto(photo: photo))
        })
    }
}

private struct DesktopAgentPhoto: View {
    let photo: AgentPhotoReference
    @State private var image: NSImage?
    @State private var failed = false
    @State private var attempt = 0
    @State private var expired = false

    var body: some View {
        Group {
            if expired || photo.isExpired() {
                Label("Photo expired", systemImage: "photo")
                    .foregroundStyle(.secondary)
            } else if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 320, maxHeight: 320)
                    .clipShape(.rect(cornerRadius: 10))
                    .accessibilityLabel("Photo from Agent")
            } else if failed {
                Button("Retry photo download", systemImage: "arrow.clockwise") { attempt += 1 }
                    .buttonStyle(.borderless)
            } else {
                ProgressView("Loading photo…")
                    .controlSize(.small)
            }
        }
        .task(id: attempt) {
            guard !expired, !photo.isExpired(), image == nil else { return }
            failed = false
            do {
                let data = try await AgentAttachmentTransfer.downloadAgentPhoto(photo)
                guard !Task.isCancelled, !expired, !photo.isExpired() else { return }
                image = NSImage(data: data)
                failed = image == nil
            } catch AgentAttachmentTransfer.TransferError.expired, AgentAttachmentTransfer.TransferError.http(410) {
                if !Task.isCancelled { expired = true }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .task(id: photo.expiresAt) {
            do {
                try await Task.sleep(for: .seconds(max(0, photo.expiresAt.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                expired = true
                image = nil
            } catch { return }
        }
    }
}
