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
        .frame(minWidth: 540, idealWidth: 620, minHeight: 560, idealHeight: 680, maxHeight: .infinity)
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
