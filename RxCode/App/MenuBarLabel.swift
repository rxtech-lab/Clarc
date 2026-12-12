import RxCodeChatKit
import RxCodeCore
import SwiftUI

// MARK: - Menu Bar Agent Selection

enum MenuBarAgentSelection: Hashable {
    case claudeCode
    case codex
    case google
    case other(AgentProvider)

    static let pickerChoices: [MenuBarAgentSelection] = [.claudeCode, .codex, .google]

    var pickerTitle: String {
        switch self {
        case .claudeCode: return AgentProvider.claudeCode.displayNameText
        case .codex: return AgentProvider.codex.displayNameText
        case .google: return "Google"
        case .other(let provider): return provider.displayNameText
        }
    }

    var headerTitle: String {
        "\(pickerTitle) Usage"
    }

    var shortLabel: String {
        switch self {
        case .claudeCode: return "CC"
        case .codex: return "CODEX"
        case .google: return "GOOGLE"
        case .other(.claudeCode): return "CC"
        case .other(.codex): return "CODEX"
        case .other(.acp): return "ACP"
        case .other(.localAgent): return "LOCAL"
        case .other(.flowcy): return "FLOWCY"
        }
    }

    @MainActor
    static func current(in appState: AppState) -> MenuBarAgentSelection {
        switch appState.selectedAgentProvider {
        case .claudeCode: return .claudeCode
        case .codex: return .codex
        case .acp where appState.isSelectedProviderGoogleAntigravity: return .google
        case let other: return .other(other)
        }
    }
}

// MARK: - Menu Bar Label

struct MenuBarLabel: View {
    @Environment(AppState.self) private var appState
    @State private var memoryText = "—"

    var body: some View {
        let inProgress = appState.inProgressSessionCount
        let selection = MenuBarAgentSelection.current(in: appState)
        let metric = metric(for: selection)
        let _ = appState.ciStatusRevision
        let ciFailing = appState.anyCIFailing

        Group {
            if let image = Self.renderLabelImage(agentText: selection.shortLabel, metricText: metric.text, metricLabel: metric.label, inProgress: inProgress, ciFailing: ciFailing) {
                Image(nsImage: image)
            } else {
                Image(systemName: "message")
            }
        }
        .accessibilityLabel("\(selection.pickerTitle), \(metric.text) \(metric.label), \(inProgress) active jobs")
        .help(metric.help)
        .task(id: selection) {
            memoryText = "—"
            guard selection == .other(.localAgent) else { return }
            while !Task.isCancelled {
                let bytes = await appState.localModels.manager.loadedModelMemoryBytes()
                guard !Task.isCancelled else { return }
                memoryText = bytes.map {
                    ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .memory)
                } ?? "—"
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    break
                }
            }
        }
    }

    private func metric(for selection: MenuBarAgentSelection) -> (text: String, label: String, help: String) {
        switch selection {
        case .claudeCode:
            return rateLimitMetric(for: .claudeCode)
        case .codex:
            return rateLimitMetric(for: .codex)
        case .google:
            let windows = appState.googleAntigravityQuotaWindows()
            let usesFiveHour = windows == nil || windows?.fiveHour != nil
            let percent = usesFiveHour ? windows?.fiveHour?.value : windows?.weekly?.value
            let label = usesFiveHour ? "5h" : "7d"
            let text = percent.map(RateLimitUsage.formattedPercent) ?? "—%"
            return (text, label, "Google \(label) usage limit: \(text)")
        case .other(.localAgent):
            return (memoryText, "Model RAM",
                    "Local model process memory: \(memoryText). Includes model weights, cache, and runtime overhead; excludes other apps and system memory.")
        case .other(.claudeCode):
            return rateLimitMetric(for: .claudeCode)
        case .other(.codex):
            return rateLimitMetric(for: .codex)
        case .other(let provider):
            return ("", "", "\(provider.displayNameText) activity")
        }
    }

    private func rateLimitMetric(for provider: AgentProvider) -> (text: String, label: String, help: String) {
        let usage = appState.cachedRateLimitUsage(for: provider)
        let usesFiveHour = provider == .claudeCode || (usage?.hasFiveHourLimit ?? true)
        let percent = usesFiveHour ? usage?.fiveHourPercent : usage?.sevenDayPercent
        let label = usesFiveHour ? "5h" : "7d"
        let text = percent.map(RateLimitUsage.formattedPercent) ?? "—%"
        return (text, label, "\(provider.displayNameText) \(label) usage limit: \(text)")
    }

    @MainActor
    private static func renderLabelImage(agentText: String, metricText: String, metricLabel: String, inProgress: Int, ciFailing: Bool) -> NSImage? {
        let content = MenuBarLabelContent(
            agentText: agentText,
            metricText: metricText,
            metricLabel: metricLabel,
            statusText: inProgress > 0 ? "\(inProgress)job\(inProgress == 1 ? "" : "s")" : "IDLE",
            ciFailing: ciFailing
        )
        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        guard let cgImage = renderer.cgImage else { return nil }
        let size = NSSize(width: CGFloat(cgImage.width) / renderer.scale,
                          height: CGFloat(cgImage.height) / renderer.scale)
        let image = NSImage(cgImage: cgImage, size: size)
        image.isTemplate = true
        return image
    }
}

private struct MenuBarLabelContent: View {
    private static let textSize: CGFloat = 9

    let agentText: String
    let metricText: String
    let metricLabel: String
    let statusText: String
    let ciFailing: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(agentText)
                .font(.system(size: Self.textSize, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: 18, alignment: .center)

            VStack(alignment: .leading, spacing: -1) {
                if !metricLabel.isEmpty { metricLine }
                Text(statusText)
                    .font(.system(size: Self.textSize, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)

            // Template-rendered, so this shows as a monochrome glyph rather than
            // a red dot — the icon shape signals the CI failure.
            if ciFailing {
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: Self.textSize + 1, weight: .bold))
                    .frame(height: 18, alignment: .center)
            }
        }
        .padding(.vertical, 1)
        .fixedSize(horizontal: true, vertical: true)
        .foregroundStyle(.black)
    }

    private var metricLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(metricText)
                .font(.system(size: Self.textSize, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text(metricLabel)
                .font(.system(size: Self.textSize, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}
