import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// The turn the Mac is streaming, shown after the recorded debate.
struct MobileDebateLiveTurn: Equatable {
    let speaker: String
    let model: String?
    let display: String
    let tools: [ToolCall]
    let writesPlan: Bool
}

/// Renders the debate with the same message list and bubbles as a regular
/// thread. Speaker names and plan-version links are list accessories.
struct MobileDebateTranscript: View {
    let goal: String
    let messages: [DebateMessage]
    let versions: [DebatePlanVersion]
    let live: MobileDebateLiveTurn?
    let error: String?
    let shouldScrollToBottom: Bool
    let openVersion: (UUID?) -> Void

    @State private var isAtBottom = true

    private static let goalID = UUID(uuidString: "D0000000-0000-0000-0000-000000000001")!
    private static let liveID = UUID(uuidString: "D0000000-0000-0000-0000-000000000002")!

    private enum Accessory {
        case speaker(name: String, model: String?, live: Bool)
        case version(UUID?, title: String, fromUser: Bool)
        case error(String)
    }

    private struct Layout {
        var items: [ChatTranscriptListItem] = []
        var accessories: [String: Accessory] = [:]

        mutating func add(_ id: String, _ accessory: Accessory) {
            accessories[id] = accessory
            items.append(.accessory(.init(id: id, kind: .custom)))
        }
    }

    var body: some View {
        let layout = layout
        ChatTranscriptList(
            items: layout.items,
            shouldScrollToBottom: shouldScrollToBottom,
            isAtBottom: $isAtBottom,
            rowPadding: EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16),
            accessibilityIdentifier: "debate-message-list"
        ) { accessory in
            switch accessory.kind {
            case .topPadding:
                Color.clear.frame(height: 8)
            case .streamingIndicator:
                MobileStreamingIndicator()
            default:
                if let item = layout.accessories[accessory.id] { accessoryView(item) }
            }
        }
        .mobileDismissesKeyboardOnScroll(.interactively)
    }

    private var layout: Layout {
        var layout = Layout()
        layout.items.append(.accessory(.init(id: "debate-top-padding", kind: .topPadding)))
        layout.items.append(.message(ChatMessage(id: Self.goalID, role: .user, content: goal)))
        for message in messages {
            let display = message.display ?? message.text
            if message.isUser {
                if !display.isEmpty {
                    layout.items.append(.message(ChatMessage(id: message.id, role: .user, content: display)))
                }
            } else {
                layout.add("speaker-\(message.id)", .speaker(name: message.speaker, model: message.model, live: false))
                if let reply = assistantMessage(id: message.id, text: display, tools: message.tools ?? [], streaming: false) {
                    layout.items.append(.message(reply))
                }
            }
            if let versionID = message.versionID, let index = versions.firstIndex(where: { $0.id == versionID }) {
                layout.add("version-\(message.id)", .version(versionID, title: "v\(index + 1) · \(versions[index].title)",
                                                            fromUser: message.isUser))
            }
        }
        if let live {
            layout.add("speaker-live-\(live.speaker)", .speaker(name: live.speaker, model: live.model, live: true))
            if let reply = assistantMessage(id: Self.liveID, text: live.display, tools: live.tools, streaming: true) {
                layout.items.append(.message(reply))
            } else {
                layout.items.append(.accessory(.init(id: "debate-live-indicator", kind: .streamingIndicator)))
            }
            if live.writesPlan {
                layout.add("version-live", .version(nil, title: String(localized: "Live plan"), fromUser: false))
            }
        }
        if let error { layout.add("error-\(error.hashValue)", .error(error)) }
        return layout
    }

    private func assistantMessage(id: UUID, text: String, tools: [ToolCall], streaming: Bool) -> ChatMessage? {
        var blocks = tools.map(MessageBlock.toolCall)
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(.text(text, id: "\(id.uuidString)-text"))
        }
        guard !blocks.isEmpty else { return nil }
        return ChatMessage(id: id, role: .assistant, blocks: blocks, isStreaming: streaming, isResponseComplete: !streaming)
    }

    @ViewBuilder private func accessoryView(_ accessory: Accessory) -> some View {
        switch accessory {
        case let .speaker(name, model, live):
            HStack(spacing: 8) {
                Image(systemName: live ? "waveform" : "person.crop.circle")
                    .symbolEffect(.variableColor.iterative, isActive: live)
                    .foregroundStyle(ClaudeTheme.accent)
                Text(name).font(.subheadline.weight(.semibold))
                if let model {
                    Text(model).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(live ? "\(name) is responding" : [name, model].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("debate-speaker")
        case let .version(id, title, fromUser):
            Button {
                MobileHaptics.buttonTap()
                openVersion(id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text").accessibilityHidden(true)
                    Text(title).lineLimit(1)
                    Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(ClaudeTheme.accent)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(ClaudeTheme.accent.opacity(0.1), in: Capsule())
                .overlay { Capsule().strokeBorder(ClaudeTheme.accent.opacity(0.3), lineWidth: 1) }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: fromUser ? .trailing : .leading)
            .accessibilityHint("Opens this version of the plan")
            .accessibilityIdentifier("debate-plan-version")
        case let .error(message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
