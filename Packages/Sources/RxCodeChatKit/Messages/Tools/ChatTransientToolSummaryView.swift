import SwiftUI
import RxCodeCore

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
