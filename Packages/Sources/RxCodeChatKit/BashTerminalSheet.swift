import SwiftUI
import RxCodeCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Terminal-styled sheet that surfaces the output of a completed shell tool call.
/// Mirrors the look of the interactive terminal popup (dark background, monospaced
/// text, success/error chip in the header) but is read-only — we only have the
/// captured stdout/stderr to show.
struct BashTerminalSheet: View {
    let toolCall: ToolCall
    var isStreaming = false

    @Environment(\.dismiss) private var dismiss

    private var command: String {
        toolCall.shellCommandInvocation ?? ""
    }

    private var description: String? {
        toolCall.input["description"]?.stringValue
    }

    private var headerTitle: String {
        if let description, !description.isEmpty {
            return description
        }
        if toolCall.name.lowercased() == "bash" {
            return String(localized: "Bash", bundle: .module)
        }
        return toolCall.name
    }

    private var resultText: String {
        toolCall.result ?? ""
    }

    private var status: ToolActivityStatus { ToolActivityStatus(tool: toolCall, isStreaming: isStreaming) }

    var body: some View {
        VStack(spacing: 0) {
            header
            ClaudeThemeDivider()
            terminalBody
        }
        #if os(macOS)
        .frame(minWidth: 800, idealWidth: 900, minHeight: 500, idealHeight: 600)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
        .background(ClaudeTheme.surfaceElevated)
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal")
                .foregroundStyle(ClaudeTheme.accent)
            Group {
                if toolCall.activityShellCommand != nil {
                    ToolActionLabel(toolCall)
                } else {
                    Text(headerTitle)
                }
            }
            .font(.system(size: ClaudeTheme.size(13), weight: .medium))
            .foregroundStyle(ClaudeTheme.textPrimary)
            .lineLimit(1)

            Spacer()

            Text(status.label)
                .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
                .foregroundStyle(status.tint)

            Button {
                copyResult()
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(resultText.isEmpty)
            .help(String(localized: "Copy output", bundle: .module))

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Body

    @ViewBuilder
    private var terminalBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !command.isEmpty {
                    promptLine
                }
                if !resultText.isEmpty {
                    Text(resultText)
                        .font(.system(size: ClaudeTheme.messageSize(12), design: .monospaced))
                        .foregroundStyle(toolCall.isError ? ClaudeTheme.statusError : ClaudeTheme.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("(no output)", bundle: .module)
                        .font(.system(size: ClaudeTheme.messageSize(12), design: .monospaced))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }

                if !toolCall.detectedShellFileChanges.isEmpty {
                    ClaudeThemeDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Detected File Changes")
                            .font(.system(size: ClaudeTheme.messageSize(11), weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        ShellDetectedChangesView(changes: toolCall.detectedShellFileChanges)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ClaudeTheme.codeBackground)
    }

    @ViewBuilder
    private var promptLine: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("$")
                .font(.system(size: ClaudeTheme.messageSize(12), weight: .bold, design: .monospaced))
                .foregroundStyle(ClaudeTheme.semanticForeground(ClaudeTheme.accent, on: ClaudeTheme.codeBackground))
            Text(command)
                .font(.system(size: ClaudeTheme.messageSize(12), design: .monospaced))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copyResult() {
#if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(resultText, forType: .string)
#elseif os(iOS)
        UIPasteboard.general.string = resultText
#endif
    }
}
