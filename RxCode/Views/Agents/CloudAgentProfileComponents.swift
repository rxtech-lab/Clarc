import RxCodeCore
import SwiftUI

@Observable
final class CloudProfileAction {
    private(set) var label: String?
    var error: String?

    func perform(_ label: String, operation: @escaping @MainActor () async throws -> Void) {
        guard self.label == nil else { return }
        self.label = label
        Task {
            defer { self.label = nil }
            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct CloudProfileSheet<Content: View>: View {
    let title: String
    let action: CloudProfileAction
    var minWidth: CGFloat = 540
    var idealWidth: CGFloat = 620
    var minHeight: CGFloat = 560
    @ViewBuilder let content: () -> Content

    var body: some View {
        NavigationStack {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(title)
                .disabled(action.label != nil)
                .overlay {
                    if let label = action.label {
                        ProgressView(label)
                            .padding(22)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .shadow(radius: 8)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                }
        }
        .frame(minWidth: minWidth, idealWidth: idealWidth, minHeight: minHeight, idealHeight: max(minHeight, 680), maxHeight: .infinity)
        .interactiveDismissDisabled(action.label != nil)
        .alert("Cloud Agents", isPresented: Binding(
            get: { action.error != nil },
            set: { if !$0 { action.error = nil } }
        )) {
            Button("OK") { action.error = nil }
        } message: {
            Text(action.error ?? "")
        }
    }
}

func cloudOptional(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

struct CloudAgentSettingsHeader: View {
    let agent: CloudAgentContact
    let api: CloudAgentClient
    let subtitle: LocalizedStringKey

    var body: some View {
        HStack(spacing: 16) {
            DesktopCloudAgentAvatar(contact: agent, api: api, size: 60)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(agent.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .help(agent.name)
                    DesktopCloudTag()
                }
                Text(subtitle)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }
}

extension View {
    func cloudSettingsCard(highlighted: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        return padding(16)
            .background(highlighted ? ClaudeTheme.accent.opacity(0.06) : Color.primary.opacity(0.045), in: shape)
            .overlay {
                shape.strokeBorder(highlighted ? ClaudeTheme.accent.opacity(0.7) : Color.secondary.opacity(0.25),
                                   lineWidth: highlighted ? 1 : 0.5)
            }
    }
}
