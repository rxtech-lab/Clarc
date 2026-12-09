import SwiftUI
import RxCodeCore

/// Name of the coordinate space spanning the chat scroll content. Containers
/// (`MessageListView`, `MobileChatView`) declare it on their scroll content so
/// message rows and the dynamic tail spacer can be measured in a common space.
public nonisolated let chatContentCoordinateSpace = "rxcode.chat.content"

private enum ChatTrackedMessageGeometryKey: EnvironmentKey {
    static var defaultValue: (CGFloat) -> Void { { _ in } }
}

extension EnvironmentValues {
    /// The message whose on-screen geometry the container wants reported back —
    /// the latest user message, used to size the dynamic tail spacer.
    @Entry public var chatTrackedMessageID: UUID?
    /// Callback invoked with the tracked message's `minY` in
    /// `chatContentCoordinateSpace` whenever it changes.
    public var chatTrackedMessageGeometry: (CGFloat) -> Void {
        get { self[ChatTrackedMessageGeometryKey.self] }
        set { self[ChatTrackedMessageGeometryKey.self] = newValue }
    }
}

public struct ChatMessageListView: View {
    private let messages: [ChatMessage]
    private let transientGroupMinSize: Int

    @Environment(\.chatTrackedMessageID) private var trackedMessageID
    @Environment(\.chatTrackedMessageGeometry) private var trackedMessageGeometry

    public init(messages: [ChatMessage], transientGroupMinSize: Int = 2) {
        self.messages = messages
        self.transientGroupMinSize = transientGroupMinSize
    }

    public var body: some View {
        let tracked = trackedMessageID
        let report = trackedMessageGeometry
        ForEach(chatMessageGroups(messages, minGroupSize: transientGroupMinSize)) { group in
            if group.isTransientGroup {
                ChatTransientGroupSummaryView(messages: group.messages)
                    .background(alignment: .top) {
                        ForEach(group.messages.map(\.id), id: \.self) { messageID in
                            Color.clear
                                .frame(height: 1)
                                .id(messageID)
                        }
                    }
                    .transition(messageFadeTransition(role: .assistant))
                    .chatMessageListRowStyle()
            } else if let message = group.messages.first {
                ChatMessageBubble(message: message)
                    // Report the tracked (latest user) message's position so the
                    // container can size the tail spacer. A true no-op for every
                    // other row: the transform short-circuits to a constant.
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        message.id == tracked
                            ? proxy.frame(in: .named(chatContentCoordinateSpace)).minY
                            : 0
                    } action: { newValue in
                        if message.id == tracked { report(newValue) }
                    }
                    .id(message.id)
                    .transition(messageFadeTransition(role: message.role))
                    .chatMessageListRowStyle()
            }
        }
    }

    private func messageFadeTransition(role: Role) -> AnyTransition {
        let anchor: UnitPoint = role == .user ? .bottomTrailing : .bottomLeading
        return .opacity.combined(with: .scale(scale: 0.97, anchor: anchor))
    }
}

extension View {
    func chatMessageListRowStyle() -> some View {
        #if os(macOS)
        padding(EdgeInsets(top: 8, leading: 20, bottom: 24, trailing: 20))
            .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 24, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        #else
        listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 24, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        #endif
    }
}

struct ChatTransientGroupSummaryView: View {
    let messages: [ChatMessage]

    private var allToolCalls: [ToolCall] {
        messages.flatMap { $0.blocks.compactMap(\.toolCall) }
    }

    var body: some View {
        let completionTitle = chatActivityCompletion(in: messages)?.displayTitle
        HStack(alignment: .top, spacing: 0) {
            #if os(macOS)
            ChatTransientToolSummaryView(
                tools: allToolCalls,
                isStreaming: messages.contains(where: \.isStreaming),
                completionTitle: completionTitle
            )
            #else
            ToolActivityGroupView(
                tools: allToolCalls,
                isStreaming: messages.contains(where: \.isStreaming),
                completionTitle: completionTitle
            )
            #endif
            Spacer(minLength: 40)
        }
    }
}

public struct ChatTransientToolSummaryView: View {
    let tools: [ToolCall]
    var isStreaming = false
    /// The outcome the agent reported when it finished this activity.
    var completionTitle: String?
    @State private var isExpanded = false

    public init(tools: [ToolCall], isStreaming: Bool = false, completionTitle: String? = nil) {
        self.tools = tools
        self.isStreaming = isStreaming
        self.completionTitle = completionTitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: completionTitle == nil ? "eye.slash" : "checkmark.circle")
                        .font(.system(size: ClaudeTheme.messageSize(13)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        // Both icons share one width so stacked group titles line up.
                        .frame(width: ClaudeTheme.messageSize(18))
                    Group {
                        if let completionTitle {
                            Text(verbatim: completionTitle)
                        } else if let latest = tools.last {
                            ToolActionLabel(latest)
                        } else {
                            Text("Tool calls")
                        }
                    }
                    .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Text(tools.count == 1 ? "1 tool call" : "\(tools.count) tool calls")
                        .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .modifier(ToolGroupCountTransition(count: tools.count))
                    Image(systemName: "chevron.down")
                        .font(.system(size: ClaudeTheme.messageSize(10), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    ToolGroupFileChangesView(tools: tools)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("tool-calls-toggle")

            if isExpanded {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(tools, id: \.id) { toolCall in
                        ToolResultView(toolCall: toolCall, isMessageStreaming: isStreaming)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .move(edge: .top)),
                                removal: .opacity
                            ))
                    }
                }
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .top)),
                    removal: .opacity.combined(with: .move(edge: .top))
                ))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: isExpanded)
    }
}

/// The outcome an agent reports when it finishes a browser or computer-use activity,
/// shown on its own when no tool calls precede it, such as after the user cancels.
struct ActivityCompletionRow: View {
    let directive: AgentDirective

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: ClaudeTheme.messageSize(13)))
                .foregroundStyle(ClaudeTheme.textTertiary)
                .frame(width: ClaudeTheme.messageSize(18))
            Text(verbatim: directive.displayTitle)
                .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .lineLimit(2)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("activity-completion")
    }
}
