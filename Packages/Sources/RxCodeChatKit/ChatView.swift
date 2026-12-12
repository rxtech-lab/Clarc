import Combine
import SwiftUI
import RxCodeCore

#if os(macOS)

extension EnvironmentValues {
    @Entry public var chatReadOnlyReason: String? = nil
}

public struct ChatView<InputAccessory: View, BottomAccessory: View, AboveInputAccessory: View>: View {
    private static var defaultEmptyStateMaxWidth: CGFloat { 720 }

    @Environment(WindowState.self) private var windowState
    @Environment(ChatBridge.self) private var chatBridge
    @Environment(\.chatReadOnlyReason) private var readOnlyReason
    @State private var composerExpandedWidth: CGFloat = 0

    private let showsStatusLine: Bool
    private let inputAccessory: InputAccessory
    private let leadingInputAccessory: AnyView?
    private let composerFooter: AnyView?
    private let statusAccessory: AnyView?
    private let bottomAccessory: BottomAccessory
    private let aboveInputAccessory: AboveInputAccessory

    public init(
        showsStatusLine: Bool = true,
        @ViewBuilder inputAccessory: () -> InputAccessory,
        @ViewBuilder bottomAccessory: () -> BottomAccessory = { EmptyView() },
        @ViewBuilder aboveInputAccessory: () -> AboveInputAccessory = { EmptyView() }
    ) {
        self.init(showsStatusLine: showsStatusLine, leadingInputAccessory: nil, inputAccessory: inputAccessory,
                  bottomAccessory: bottomAccessory, aboveInputAccessory: aboveInputAccessory,
                  composerFooter: nil, statusAccessory: nil)
    }

    public init<LeadingInputAccessory: View, StatusAccessory: View>(
        showsStatusLine: Bool = true,
        @ViewBuilder leadingInputAccessory: () -> LeadingInputAccessory,
        @ViewBuilder inputAccessory: () -> InputAccessory,
        @ViewBuilder bottomAccessory: () -> BottomAccessory = { EmptyView() },
        @ViewBuilder aboveInputAccessory: () -> AboveInputAccessory = { EmptyView() },
        @ViewBuilder statusAccessory: () -> StatusAccessory
    ) {
        self.init(showsStatusLine: showsStatusLine, leadingInputAccessory: AnyView(leadingInputAccessory()),
                  inputAccessory: inputAccessory, bottomAccessory: bottomAccessory,
                  aboveInputAccessory: aboveInputAccessory, composerFooter: nil,
                  statusAccessory: AnyView(statusAccessory()))
    }

    /// Adds a context strip docked under the composer card (project, branch,
    /// permission mode).
    public init<LeadingInputAccessory: View, ComposerFooter: View, StatusAccessory: View>(
        showsStatusLine: Bool = true,
        @ViewBuilder leadingInputAccessory: () -> LeadingInputAccessory,
        @ViewBuilder inputAccessory: () -> InputAccessory,
        @ViewBuilder bottomAccessory: () -> BottomAccessory = { EmptyView() },
        @ViewBuilder aboveInputAccessory: () -> AboveInputAccessory = { EmptyView() },
        @ViewBuilder composerFooter: () -> ComposerFooter,
        @ViewBuilder statusAccessory: () -> StatusAccessory
    ) {
        self.init(showsStatusLine: showsStatusLine, leadingInputAccessory: AnyView(leadingInputAccessory()),
                  inputAccessory: inputAccessory, bottomAccessory: bottomAccessory,
                  aboveInputAccessory: aboveInputAccessory, composerFooter: AnyView(composerFooter()),
                  statusAccessory: AnyView(statusAccessory()))
    }

    private init(
        showsStatusLine: Bool,
        leadingInputAccessory: AnyView?,
        inputAccessory: () -> InputAccessory,
        bottomAccessory: () -> BottomAccessory,
        aboveInputAccessory: () -> AboveInputAccessory,
        composerFooter: AnyView?,
        statusAccessory: AnyView?
    ) {
        self.showsStatusLine = showsStatusLine
        self.leadingInputAccessory = leadingInputAccessory
        self.composerFooter = composerFooter
        self.inputAccessory = inputAccessory()
        self.bottomAccessory = bottomAccessory()
        self.aboveInputAccessory = aboveInputAccessory()
        self.statusAccessory = statusAccessory
    }

    private var isEmptyState: Bool {
        windowState.currentSessionId == nil
            && chatBridge.messages.isEmpty
            && !chatBridge.isStreaming
    }

    public var body: some View {
        VStack(spacing: 0) {
            if chatBridge.studioKind == .video {
                // Video models get a studio — player, render progress and a
                // list of generations — instead of the message list.
                VideoStudioView {
                    composer
                    bottomAccessory
                }
            } else if chatBridge.studioKind == .image {
                ImageStudioView {
                    composer
                    bottomAccessory
                }
            } else if chatBridge.studioKind == .audio {
                AudioStudioView {
                    composer
                    bottomAccessory
                }
            } else if chatBridge.studioKind == .decision {
                DecisionStudioView {
                    composer
                    bottomAccessory
                }
            } else if isEmptyState {
                emptyStateLayout
            } else {
                messageScrollView

                composer
                bottomAccessory
            }

            if showsStatusLine { StatusLineView(accessory: statusAccessory) }
        }
        .coordinateSpace(.named(AtMentionPopupPlacement.coordinateSpace))
        .background(ClaudeTheme.background)
        .onKeyPress(.escape, phases: .down) { _ in
            // Escape takes back what the user queued, never work an agent assigned here.
            if let last = windowState.messageQueue.last(where: { $0.assignmentJobID == nil }) {
                chatBridge.removeQueuedMessage(id: last.id)
                return .handled
            }
            guard chatBridge.isStreaming else { return .ignored }
            Task { await chatBridge.cancelStreaming() }
            return .handled
        }
    }

    private var pendingComputerUseRequest: PermissionRequest? {
        windowState.pendingPermissions.first {
            $0.isShown(inSession: windowState.currentSessionId) && ComputerUsePresentation.recognizes($0.toolName)
        }
    }

    @ViewBuilder
    private var composer: some View {
        if let readOnlyReason {
            Label(readOnlyReason, systemImage: "lock")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding()
        } else if let request = pendingComputerUseRequest {
            // Replace the editor while approval is pending so its native text view
            // cannot retain keyboard focus behind the confirmation panel.
            VStack(alignment: .leading, spacing: 16) {
                Label("Confirm computer use for this session", systemImage: "desktopcomputer")
                    .font(.headline)
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Text(request.isRelayed(toSession: windowState.currentSessionId)
                    ? "A subagent is waiting to use your computer. Confirm to allow computer use for the rest of its session."
                    : "Codex is waiting to use your computer. Confirm to allow computer use for the rest of this session.")
                    .font(.callout)
                    .foregroundStyle(ClaudeTheme.textSecondary)
                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    Button("Deny", role: .destructive) {
                        Task { await chatBridge.computerUseDecisionHandler?(request, .deny) }
                    }
                    Button("Confirm for This Session") {
                        Task { await chatBridge.computerUseDecisionHandler?(request, .allowSessionTool) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: 140, alignment: .leading)
            .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge))
            .overlay {
                RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
                    .strokeBorder(ClaudeTheme.accent.opacity(0.5), lineWidth: 1)
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
            .accessibilityIdentifier("computer-use-session-banner")
        } else {
            InputBarView(leadingAccessory: leadingInputAccessory, footerAccessory: composerFooter, accessory: inputAccessory) {
                aboveInputAccessory
            }
        }
    }

    // MARK: - Empty State

    private var emptyStateTitle: String {
        if let project = windowState.selectedProject, !project.isGlobalChat {
            let name = project.name
            return String(format: String(localized: "What should we build in %@?", bundle: .module), name)
        }
        return String(localized: "How can I help you?", bundle: .module)
    }

    private var emptyStateSubtitle: String? {
        guard let project = windowState.selectedProject, !project.isGlobalChat else { return nil }
        return (project.path as NSString).abbreviatingWithTildeInPath
    }

    private var emptyStateHeader: some View {
        VStack(spacing: 10) {
            Image(systemName: windowState.selectedProject?.isGlobalChat == false ? "folder.fill" : "sparkles")
                .font(.system(size: ClaudeTheme.size(17), weight: .medium))
                .foregroundStyle(ClaudeTheme.accent)
                .frame(width: 40, height: 40)
                .background(ClaudeTheme.accentSubtle, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium))
                .overlay {
                    RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium)
                        .strokeBorder(ClaudeTheme.accent.opacity(0.25), lineWidth: 1)
                }
                .accessibilityHidden(true)

            Text(emptyStateTitle)
                .font(.system(size: ClaudeTheme.size(24), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            if let emptyStateSubtitle {
                Text(verbatim: emptyStateSubtitle)
                    .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
                    .foregroundStyle(ClaudeTheme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(emptyStateSubtitle)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
    }

    private var emptyStateMaxWidth: CGFloat {
        max(Self.defaultEmptyStateMaxWidth, composerExpandedWidth)
    }

    private var emptyStateLayout: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            VStack(spacing: 22) {
                emptyStateHeader

                composer
                bottomAccessory
            }
            .frame(maxWidth: emptyStateMaxWidth)
            .frame(maxWidth: .infinity)
            .onPreferenceChange(ComposerExpandedWidthPreferenceKey.self) { width in
                composerExpandedWidth = width
            }

            Spacer(minLength: 24)
        }
    }

    // MARK: - Messages

    private var messageScrollView: some View {
        MessageListView()
    }
}

public extension ChatView where InputAccessory == EmptyView, BottomAccessory == EmptyView, AboveInputAccessory == EmptyView {
    init() {
        self.init(inputAccessory: { EmptyView() }, bottomAccessory: { EmptyView() }, aboveInputAccessory: { EmptyView() })
    }
}

public extension ChatView where BottomAccessory == EmptyView, AboveInputAccessory == EmptyView {
    init(@ViewBuilder inputAccessory: () -> InputAccessory) {
        self.init(inputAccessory: inputAccessory, bottomAccessory: { EmptyView() }, aboveInputAccessory: { EmptyView() })
    }
}

public extension ChatView where AboveInputAccessory == EmptyView {
    init(
        @ViewBuilder inputAccessory: () -> InputAccessory,
        @ViewBuilder bottomAccessory: () -> BottomAccessory
    ) {
        self.init(inputAccessory: inputAccessory, bottomAccessory: bottomAccessory, aboveInputAccessory: { EmptyView() })
    }
}
#endif
