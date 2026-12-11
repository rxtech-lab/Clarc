import RxCodeCore
import SwiftUI

/// Renders the current thread's title as a button that reveals the
/// generated thread summary in a popover when tapped. Falls back to
/// plain title text when no summary is available.
struct ThreadTitlePopoverButton: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.usesCompactWorkspaceToolbar) private var usesCompactToolbar

    let title: String

    @State private var showingPopover = false

    private var summaryItem: ThreadSummaryItem? {
        // Only meaningful while a chat thread is showing — any General route
        // (Tasks, Briefing) replaces the whole detail pane.
        guard windowState.generalRoute == nil,
              let sessionId = windowState.currentSessionId
        else { return nil }
        _ = appState.threadSummaryRevision
        return appState.threadStore.threadSummaryItem(sessionId: sessionId)
    }

    private var trimmedSummary: String {
        summaryItem?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var titleWidth: CGFloat { usesCompactToolbar ? 96 : 160 }

    var body: some View {
        let hasSummary = !trimmedSummary.isEmpty
        if hasSummary {
            Button {
                showingPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(title)
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
                .toolbarTitleWidth(maxWidth: titleWidth)
                .padding(.trailing, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .help("Show thread summary")
            .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
                ThreadSummaryPopoverContent(item: summaryItem)
            }
        } else {
            Text(title)
                .foregroundStyle(ClaudeTheme.textPrimary)
                .toolbarTitleWidth(maxWidth: titleWidth)
                .padding(.trailing, 16)
                .help(title)
        }
    }
}

private struct ThreadSummaryPopoverContent: View {
    let item: ThreadSummaryItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let item {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(3)

                Text(item.updatedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 11))
                    .foregroundStyle(ClaudeTheme.textTertiary)

                ClaudeThemeDivider()

                ScrollView {
                    Text(Self.attributedSummary(item.summary))
                        .font(.system(size: 12.5))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 320)
            } else {
                Text("No summary yet")
                    .font(.system(size: 12.5))
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
        }
        .padding(14)
        .frame(minWidth: 360, idealWidth: 420, maxWidth: 480)
    }

    private static func attributedSummary(_ text: String) -> AttributedString {
        if let attr = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return attr
        }
        return AttributedString(text)
    }
}
