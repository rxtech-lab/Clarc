import SwiftUI
import RxCodeCore
import RxCodeChatKit

struct MCPServerAuthenticationSheet: View {
    let server: MCPServerInfo
    var showAuthLater = false

    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var loading = true
    @State private var saving = false
    @State private var error: String?
    @State private var finishingOAuth = false

    private var fields: [MCPMarketplaceMetadata.Field] { server.marketplace?.fields ?? [] }

    var body: some View {
        if finishingOAuth || fields.isEmpty {
            MCPOAuthSheet(server: server, showAuthLater: showAuthLater) {
                await appState.probeMCPServer(info: server)
            }
        } else {
            NavigationStack {
                Form {
                    if let instructions = server.marketplace?.instructions {
                        MarkdownContentView(text: instructions, style: .rxCodeCompact)
                    }
                    if let url = server.marketplace?.keyURL { Link("Get Credentials", destination: url) }
                    ForEach(fields) { field in
                        let value = Binding(
                            get: { values[field.id, default: ""] },
                            set: { values[field.id] = $0 }
                        )
                        LabeledContent(field.label) {
                            if field.secret {
                                SecureField(field.label, text: value, prompt: field.placeholder.map { Text(verbatim: $0) })
                                    .labelsHidden()
                            } else {
                                TextField(field.label, text: value, prompt: field.placeholder.map { Text(verbatim: $0) })
                                    .labelsHidden()
                            }
                        }
                        if let description = field.description {
                            MarkdownContentView(text: description, style: .rxCodeCompact)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)
                .disabled(saving || loading)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Authenticate \(server.name)")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(showAuthLater ? "Authenticate Later" : "Cancel") { dismiss() }
                            .disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save Credentials") { Task { await save() } }
                            .disabled(loading || saving || fields.contains { $0.required && values[$0.id, default: ""].isEmpty })
                    }
                }
            }
            .frame(width: 520, height: 420)
            .interactiveDismissDisabled(saving)
            .overlay {
                if loading || saving {
                    ProgressView(saving ? "Saving credentials…" : "Loading credentials…")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .task {
                if let metadata = server.marketplace {
                    values = await appState.mcp.marketplaceCredentials(for: metadata)
                }
                loading = false
            }
            .alert("Couldn’t Save Credentials", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) { error = nil }
            } message: {
                Text(verbatim: error ?? "")
            }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await appState.mcp.saveMarketplaceCredentials(values, for: server)
            await appState.refreshMCPServers()
            if server.marketplace?.authType == "oauth" {
                finishingOAuth = true
            } else {
                await appState.probeMCPServer(info: server)
                dismiss()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
