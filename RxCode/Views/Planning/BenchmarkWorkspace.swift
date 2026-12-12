import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct BenchmarkWorkspace<Chat: View>: View {
    @Environment(AppState.self) private var app
    @Environment(WindowState.self) private var window
    let chat: Chat
    let benchmarkID: UUID
    let baseCommit: String?
    @AppStorage("benchmarkHistoryWidth") private var historyWidth = 300.0
    @GestureState private var dividerTranslation: CGFloat = 0
    @State private var comparing = false
    @State private var picking = false
    @State private var deleting: ChatSession.Summary?

    private let minimumHistoryWidth: CGFloat = 160
    private let maximumHistoryWidth: CGFloat = 420
    private let minimumChatWidth: CGFloat = 450
    private let dividerWidth: CGFloat = 7

    var body: some View {
        // Observe provider ID promotion and new activity without losing team order.
        let chats = app.allSessionSummaries.filter { $0.benchmarkID == benchmarkID }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        GeometryReader { proxy in
            if proxy.size.width >= 680 {
                splitWorkspace(chats, width: proxy.size.width)
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Button {
                            picking = true
                        } label: {
                            Label(chats.first { $0.id == window.currentSessionId }?.benchmarkName ?? "Agent histories",
                                  systemImage: "sidebar.left").lineLimit(1)
                        }
                        .accessibilityIdentifier("benchmark-picker")
                        .popover(isPresented: $picking) {
                            histories(chats).frame(width: 232, height: min(420, CGFloat(chats.count * 58 + 62)))
                        }
                        Spacer()
                        compareButton
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    Divider()
                    chatPane
                }
            }
        }
        .environment(\.chatReadOnlyReason, readOnlyReason)
        .sheet(item: $deleting) { member in
            BenchmarkDeleteWorktreeSheet(chat: member)
        }
        .sheet(isPresented: $comparing) {
            NavigationStack {
                GeometryReader { proxy in
                    let width = max(340, proxy.size.width / CGFloat(max(1, chats.count)))
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            ForEach(chats) { chat in
                                BenchmarkColumn(chat: chat, base: baseCommit) { open(chat) }
                                    .frame(width: width, height: proxy.size.height)
                                    .overlay(alignment: .leading) {
                                        if chat.id != chats.first?.id { Divider() }
                                    }
                            }
                        }
                    }
                }
                .navigationTitle("Benchmark Results")
                .navigationSubtitle(baseCommit.map { "Changes since \($0.prefix(10))" } ?? "")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { comparing = false }.accessibilityIdentifier("benchmark-done")
                    }
                }
            }
            .frame(minWidth: 740, idealWidth: 960, maxWidth: .infinity, minHeight: 490, idealHeight: 600, maxHeight: .infinity)
        }
    }

    private func splitWorkspace(_ chats: [ChatSession.Summary], width: CGFloat) -> some View {
        let maximum = min(maximumHistoryWidth, width - dividerWidth - minimumChatWidth)
        let start = min(max(CGFloat(historyWidth), minimumHistoryWidth), maximum)

        func resizedWidth(_ translation: CGFloat) -> CGFloat {
            min(max(start + translation, minimumHistoryWidth), maximum)
        }

        func saveWidth(_ translation: CGFloat) {
            let resized = resizedWidth(translation)
            if resized != start { historyWidth = Double(resized) }
        }

        return HStack(spacing: 0) {
            histories(chats)
                .frame(width: resizedWidth(dividerTranslation))
                .frame(maxHeight: .infinity)
            Color.clear
                .frame(width: dividerWidth)
                .overlay { Divider() }
                .contentShape(Rectangle())
                .pointerStyle(.columnResize)
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($dividerTranslation) { value, translation, transaction in
                        translation = value.translation.width
                        transaction.animation = nil
                    }
                    .onEnded { saveWidth($0.translation.width) })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Agent histories width")
                .accessibilityValue("\(Int(start.rounded())) points")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: saveWidth(24)
                    case .decrement: saveWidth(-24)
                    @unknown default: break
                    }
                }
            chatPane.frame(minWidth: minimumChatWidth, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: width)
    }

    @ViewBuilder
    private var chatPane: some View {
        if window.conversationOpening?.isWithinBenchmark == true {
            ConversationOpeningView()
        } else {
            chat
        }
    }

    private var readOnlyReason: String? {
        guard let id = window.currentSessionId, app.isWorktreeChatReadOnly(id) else { return nil }
        return app.sessionsRemovingWorktree.contains(id)
            ? String(localized: "Deleting worktree…")
            : String(localized: "Worktree removed. This agent’s history is read-only.")
    }

    private var compareButton: some View {
        Button("Compare", systemImage: "rectangle.split.2x1") { comparing = true }
            .accessibilityIdentifier("benchmark-compare")
    }

    private func histories(_ chats: [ChatSession.Summary]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Agent histories")
                .font(.headline)
                .padding(.horizontal, 8).padding(.top, 6)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(chats) { member in
                        HStack(spacing: 2) {
                            historyRow(member)
                            BenchmarkWorktreeButton(chat: member) {
                                picking = false
                                deleting = member
                            }
                        }
                    }
                }
            }
            if !picking {
                compareButton.padding(.leading, 6).padding(.bottom, 4)
            }
        }
        .padding(8)
        .background(ClaudeTheme.surfaceSecondary)
    }

    private func historyRow(_ member: ChatSession.Summary) -> some View {
        let selected = member.id == window.currentSessionId
        let status = app.chatStatus(forSessionId: member.id, in: window)
        return Button { open(member) } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(member.benchmarkName).font(.body.weight(.medium)).lineLimit(2)
                    if member.worktreePath == nil {
                        Text("Worktree removed").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(member.agentProvider.displayNameText).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                switch status {
                case .awaitingPermission:
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                        .accessibilityLabel("Needs approval")
                case .streaming:
                    ProgressView().controlSize(.small)
                case .done:
                    Circle().fill(ClaudeTheme.accent).frame(width: 7, height: 7).accessibilityLabel("Unread")
                default:
                    if selected { Image(systemName: "checkmark").font(.caption.bold()) }
                }
            }
            .padding(9).contentShape(Rectangle())
            .background(selected ? ClaudeTheme.accentSubtle : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(selected ? ClaudeTheme.accent : ClaudeTheme.textPrimary)
        }
        .buttonStyle(.plain)
        .help([member.benchmarkName, member.worktreeBranch, member.worktreePath].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("benchmark-chat-\(member.model ?? member.id)")
    }

    private func open(_ chat: ChatSession.Summary) {
        comparing = false
        picking = false
        guard chat.id != window.currentSessionId || window.conversationOpening?.isWithinBenchmark == true else { return }
        app.selectSession(id: chat.id, inAgents: window.showsWorkspaceConversation, in: window)
    }
}

private struct BenchmarkWorktreeButton: View {
    @Environment(AppState.self) private var app
    let chat: ChatSession.Summary
    let action: () -> Void

    var body: some View {
        if chat.worktreePath != nil {
            let busy = app.sessionActivity[chat.id]?.isStreaming == true || app.sessionsRemovingWorktree.contains(chat.id)
            Button("Delete Worktree…", systemImage: "trash", role: .destructive, action: action)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(busy)
                .accessibilityLabel("Delete worktree for \(chat.benchmarkName)")
                .accessibilityIdentifier("benchmark-delete-worktree-\(chat.id)")
                .help(busy ? "Worktree in use" : "Delete Worktree…")
        }
    }
}

extension ChatSession.Summary {
    var benchmarkName: String {
        if let threadLabel, threadLabel.hasPrefix("Benchmark · ") {
            return String(threadLabel.dropFirst("Benchmark · ".count))
        }
        return model ?? title
    }
}

private struct BenchmarkColumn: View {
    @Environment(AppState.self) private var app
    let chat: ChatSession.Summary
    let base: String?
    let open: () -> Void
    @State private var saved: [ChatMessage]?
    @State private var changes: String?
    @State private var changesError: String?
    @State private var deleting: ChatSession.Summary?

    var body: some View {
        let live = app.sessionStates[chat.id]
        let running = live?.isStreaming == true
        let messages = live?.messages.isEmpty == false ? live?.messages : saved
        let response = messages?.last { $0.role == .assistant && !$0.content.isEmpty }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(chat.benchmarkName).font(.headline)
                    Text(chat.worktreeBranch ?? "Worktree removed")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button("View History", action: open)
                BenchmarkWorktreeButton(chat: chat) { deleting = chat }
            }
            HStack {
                if running {
                    ProgressView().controlSize(.small)
                    Text("Running…")
                } else if response?.isError == true {
                    Label("Failed", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                } else if let duration = response?.duration {
                    Label(Duration.seconds(duration).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2))), systemImage: "clock")
                }
                Spacer()
                if chat.worktreePath != nil { ThreadDiffBanner(sessionId: chat.id, isCompact: true) }
            }
            .font(.caption)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let changes {
                        Text(verbatim: changes).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            .accessibilityIdentifier("benchmark-changes-\(chat.id)")
                    } else if let changesError {
                        Text(verbatim: changesError).foregroundStyle(.secondary)
                    }
                    if let response {
                        MarkdownContentView(text: response.content)
                    } else if !running && saved != nil {
                        Text("No response recorded").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .background(.background)
        .task(id: chat.id) { saved = await app.taskRunMessages(summary: chat) }
        .sheet(item: $deleting) { member in
            BenchmarkDeleteWorktreeSheet(chat: member)
        }
        .task(id: running ? nil : chat.worktreePath) {
            changes = nil
            changesError = nil
            guard let path = chat.worktreePath, let base else { return }
            do {
                let value = try await AgentBenchmark.changeSummary(at: path, from: base)
                try Task.checkCancellation()
                changes = value
                changesError = nil
            } catch where !Task.isCancelled {
                changes = nil
                changesError = error.localizedDescription
            } catch {}
        }
    }
}
