import RxCodeCore
import RxCodeSync
import SwiftUI

/// The user's answer to a tool permission request.
enum MobilePermissionDecision {
    case deny, allowOnce, allowAlways
}

/// A tool call waiting for approval, shown at the end of the thread. The card
/// leaves the list when the Mac withdraws the request.
struct MobilePermissionCard: View {
    let confirmation: PendingConfirmationPayload
    let permission: PermissionDetailPayload
    /// Returns whether the decision was sent.
    let respond: (MobilePermissionDecision) async -> Bool

    @State private var isSending = false
    @State private var showingDetails = false

    /// How long to wait for the Mac before offering the buttons again.
    private static let confirmationTimeout: Duration = .seconds(10)

    private var isComputerUse: Bool { ComputerUsePresentation.recognizes(permission.toolName) }

    private var icon: String {
        isComputerUse ? "desktopcomputer" : ToolCategory(toolName: permission.toolName).sfSymbol
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                MobileCardIconTile(systemImage: icon, tint: ClaudeTheme.statusWarning, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Permission needed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(confirmation.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }

            if let note = permission.reviewNote {
                Label(note, systemImage: "exclamationmark.shield")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            if isComputerUse, let message = confirmation.message {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
            } else {
                preview
            }

            actions
                .disabled(isSending)
        }
        .padding(14)
        .opacity(isSending ? 0.45 : 1)
        .overlay {
            if isSending {
                ProgressView("Sending to your Mac…")
                    .font(.footnote)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
        .mobileCardSurface(rail: ClaudeTheme.statusWarning)
        .animation(.easeInOut(duration: 0.2), value: isSending)
        .sheet(isPresented: $showingDetails) {
            MobilePermissionDetailSheet(title: confirmation.title, permission: permission)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("permission-card")
    }

    private var preview: some View {
        Button {
            MobileHaptics.buttonTap()
            showingDetails = true
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Text(permission.summary ?? permission.inputJSON)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(10)
            .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows the full request")
        .accessibilityIdentifier("permission-details")
    }

    private var actions: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button(role: .destructive) { send(.deny) } label: {
                    Text(confirmation.cancelLabel).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("permission-deny")

                Button { send(.allowOnce) } label: {
                    Text(confirmation.confirmLabel).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(ClaudeTheme.accent)
                .accessibilityIdentifier("permission-allow")
            }
            if let label = permission.alwaysAllowLabel {
                Button { send(.allowAlways) } label: {
                    Text(label).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(ClaudeTheme.accent)
                .accessibilityIdentifier("permission-always-allow")
            }
        }
        .controlSize(.large)
        .font(.subheadline.weight(.medium))
    }

    private func send(_ decision: MobilePermissionDecision) {
        guard !isSending else { return }
        MobileHaptics.buttonTap()
        isSending = true
        Task {
            if await respond(decision) {
                try? await Task.sleep(for: Self.confirmationTimeout)
            }
            isSending = false
        }
    }
}

/// The complete tool input behind a permission card.
private struct MobilePermissionDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let permission: PermissionDetailPayload

    var body: some View {
        NavigationStack {
            List {
                Section("Tool") {
                    Text(permission.toolName).font(.body.monospaced()).textSelection(.enabled)
                }
                if let note = permission.reviewNote {
                    Section("Auto review") { Text(note) }
                }
                if let summary = permission.summary {
                    Section(ToolCategory(toolName: permission.toolName) == .execution ? "Command" : "File") {
                        code(summary)
                    }
                }
                Section {
                    code(permission.inputJSON)
                } header: {
                    Text("Input")
                } footer: {
                    if permission.isTruncated {
                        Text("This request is too long to show in full. Review the rest on your Mac.")
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        MobileHaptics.buttonTap()
                        dismiss()
                    }
                }
            }
        }
        .mobileSheetPresentation([.medium, .large])
    }

    private func code(_ text: String) -> some View {
        Text(text)
            .font(.footnote.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
