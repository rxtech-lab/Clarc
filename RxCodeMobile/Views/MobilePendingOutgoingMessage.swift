import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// An outgoing message that has left the composer but has not reached the
/// Mac yet. Transfer progress and delivery status sit below the outgoing bubble.
struct MobilePendingOutgoingMessage: View {
    typealias Phase = MobileAgentAttachmentDraft.PendingSend.Phase

    var messageID = UUID()
    let files: [MobileAgentAttachmentDraft.File]
    let caption: String
    let progress: Double
    let phase: Phase
    var sentAt = Date()
    var onRetry: (() -> Void)?
    var onDelete: (() -> Void)?

    private static let outgoing = Color(light: .hex(0x0A7CFF), dark: .hex(0x0A84FF))
    private static let maxImageSide: CGFloat = 240

    private var isInFlight: Bool { phase == .uploading || phase == .sending }
    private var isFailed: Bool { if case .failed = phase { true } else { false } }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            message
            statusLine
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(files.isEmpty ? "agent-pending-message" : "agent-pending-attachment")
    }

    /// A failed message resends when tapped, like Messages. Long press offers
    /// the same action next to Delete.
    @ViewBuilder
    private var message: some View {
        if isFailed, let onRetry {
            Button {
                MobileHaptics.buttonTap()
                onRetry()
            } label: {
                bubbles
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Try Again", systemImage: "arrow.clockwise") {
                    MobileHaptics.buttonTap()
                    onRetry()
                }
                if let onDelete {
                    Button("Delete Message", systemImage: "trash", role: .destructive) {
                        MobileHaptics.buttonTap()
                        onDelete()
                    }
                }
            }
            .accessibilityHint("Sends the message again")
            .accessibilityIdentifier("agent-pending-attachment-retry")
        } else {
            bubbles
        }
    }

    private var bubbles: some View {
        VStack(alignment: .trailing, spacing: 4) {
            AgentConversationBubble(message: outgoingMessage, layout: AgentBubbleLayout(startsRun: false)) { path in
                if let file = files.first(where: { $0.url.path == path }), let image = file.thumbnail {
                    return AnyView(MobileAgentPhotoCard(image: image).accessibilityLabel(file.name))
                }
                return AnyView(EmptyView())
            }
            if !files.isEmpty, isInFlight {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(Self.outgoing)
                    .frame(width: progressWidth)
                    .padding(.trailing, 5)
                    .animation(.linear(duration: 0.15), value: progress)
                    .accessibilityLabel("Upload progress")
                    .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
                    .accessibilityIdentifier("agent-pending-attachment-progress")
            } else if isInFlight {
                MobileSendingProgressBar(sentAt: sentAt)
                    .tint(Self.outgoing)
                    .padding(.trailing, 5)
            }
        }
    }

    private var outgoingMessage: ChatMessage {
        var message = ChatMessage(id: messageID, role: .user, content: caption)
        message.attachmentPaths = files.map {
            AttachmentInfo(name: $0.name, path: $0.url.path, type: $0.thumbnail == nil ? "file" : "image",
                           width: $0.thumbnail?.width, height: $0.thumbnail?.height)
        }
        return message
    }

    @ViewBuilder
    private var statusLine: some View {
        switch phase {
        case .uploading:
            Text("Uploading…")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
        case .sending:
            Text("Sending…")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
        case .delivered:
            Text("Delivered")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
                .transition(.opacity)
        case .failed(let reason):
            Button {
                MobileHaptics.buttonTap()
                onRetry?()
            } label: {
                HStack(spacing: 4) {
                    Text("Not Delivered · Tap to Resend")
                    Image(systemName: "exclamationmark.circle.fill")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
                .padding(.vertical, 4)
                .padding(.trailing, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onRetry == nil)
            .accessibilityLabel("Not delivered. \(reason)")
            .accessibilityHint("Sends the message again")
            .accessibilityIdentifier("agent-pending-attachment-failed")
            .transition(.opacity)
        }
    }

    /// The progress bar spans the widest attachment above it.
    private var progressWidth: CGFloat {
        files.map { file in
            file.thumbnail.map { MobileAgentPhoto.size(of: $0).width } ?? Self.maxImageSide
        }.max() ?? Self.maxImageSide
    }

}

/// Reads the draft's pending message so upload progress refreshes only this row.
/// State is passed in because transcript cells don't inherit environment objects.
struct MobileAgentPendingSendRow: View {
    let state: MobileAppState
    let draft: MobileAgentAttachmentDraft
    /// Receives the thread a retried send started.
    var onDelivered: ((String) -> Void)?

    var body: some View {
        if let pending = draft.pending {
            MobilePendingOutgoingMessage(
                messageID: pending.id, files: pending.files,
                caption: pending.caption,
                progress: pending.progress,
                phase: pending.phase,
                onRetry: {
                    Task {
                        if let session = try? await draft.retryPending(in: state) { onDelivered?(session) }
                    }
                },
                onDelete: { draft.clearPending(id: pending.id) }
            )
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
        }
    }
}

/// A text has no byte count to report, so like Messages the bar advances
/// quickly, then holds near the end until the Mac confirms the message.
private struct MobileSendingProgressBar: View {
    let sentAt: Date
    private static let step: TimeInterval = 0.25
    private static let duration: TimeInterval = 20

    var body: some View {
        // The schedule ends, so a message waiting for a connection costs nothing.
        TimelineView(.explicit(stride(from: 0, through: Self.duration, by: Self.step).map(sentAt.addingTimeInterval))) { context in
            let elapsed = max(0, context.date.timeIntervalSince(sentAt))
            let progress = 0.08 + 0.82 * (1 - exp(-elapsed / 4))
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .animation(.linear(duration: Self.step), value: progress)
        }
        .frame(width: 120)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sending…")
        .accessibilityIdentifier("agent-pending-message-progress")
    }
}

/// Reads one unconfirmed message, so a status change refreshes only its row.
struct MobileAgentOutboxRow: View {
    let outbox: MobileAgentOutbox
    let messageID: UUID

    var body: some View {
        if let message = outbox.messages.first(where: { $0.id == messageID }) {
            MobilePendingOutgoingMessage(
                messageID: message.id, files: [], caption: message.text, progress: 0,
                phase: message.failure.map { .failed($0) } ?? .sending,
                sentAt: message.sentAt,
                onRetry: { outbox.retry(messageID) },
                onDelete: { withAnimation(.easeOut(duration: 0.2)) { outbox.remove(messageID) } }
            )
        }
    }
}

#Preview("Pending outgoing") {
    let data = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 320)).pngData { context in
        UIColor.systemTeal.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
    }
    let photo = try? MobileAgentAttachmentDraft.File(name: "Photo.png", data: data)
    ScrollView {
        VStack(spacing: 24) {
            MobilePendingOutgoingMessage(files: photo.map { [$0] } ?? [], caption: "Here is the screenshot", progress: 0.45, phase: .uploading)
            MobilePendingOutgoingMessage(files: photo.map { [$0] } ?? [], caption: "", progress: 1, phase: .sending)
            MobilePendingOutgoingMessage(files: [], caption: "On my way", progress: 0, phase: .sending)
            MobilePendingOutgoingMessage(files: photo.map { [$0] } ?? [], caption: "Here is the screenshot", progress: 1,
                                         phase: .failed("The network connection was lost."), onRetry: {}, onDelete: {})
        }
        .padding()
    }
}
