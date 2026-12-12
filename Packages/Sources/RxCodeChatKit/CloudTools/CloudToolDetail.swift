import RxCodeCore
import SwiftUI

struct CloudToolDetail: View {
    let model: CloudToolsModel
    let entry: CloudMCPMarketplaceEntry?
    let connection: CloudMCPConnection?
    @State private var editingConnection = false
    @State private var editingAccess = false

    private var builtIn: Bool { entry == nil && connection == nil }
    private var title: String { connection?.label ?? entry?.title ?? "Flowcy Tools" }
    private var enabled: Bool { connection.map { model.enabled.contains($0.id) } ?? model.builtIn }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 15) {
                    CloudToolIcon(entry: entry, builtIn: builtIn, size: 60)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.title2.bold())
                        Text(entry?.publisher ?? entry?.category ?? connection?.marketplaceTitle
                             ?? (builtIn ? "Built-in" : "MCP server"))
                            .foregroundStyle(.secondary)
                    }
                }
                if builtIn {
                    Text("Allow this agent to send email, update tasks and manage GitHub work using your Flowcy account.")
                    access
                    NavigationLink {
                        FlowcyToolsCatalogView(api: model.api)
                    } label: {
                        Label("Browse Flowcy Tools", systemImage: "list.bullet")
                    }
                } else {
                    if let connection {
                        access
                        connectionInfo(connection)
                    } else if let entry {
                        Button("Connect Server", systemImage: "plus") { editingConnection = true }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        LabeledContent("Authentication", value: entry.authenticationLabel)
                    }
                    if let description = entry?.description ?? entry?.shortDescription {
                        MarkdownContentView(text: description)
                    }
                    if let raw = entry?.documentationUrl, let url = URL(string: raw), url.scheme == "https" {
                        Link("Documentation", destination: url)
                    }
                    if let connection, !connection.discoveredTools.isEmpty {
                        Divider()
                        Text("Available tools (\(connection.discoveredTools.count))").font(.headline)
                        ForEach(connection.discoveredTools, id: \.name) { tool in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(tool.name).font(.body.monospaced().weight(.medium))
                                if let description = tool.description {
                                    MarkdownContentView(text: description).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
        .sheet(isPresented: $editingAccess) {
            CloudToolAccessSheet(model: model, connection: connection, title: title, enabled: enabled)
        }
        .sheet(isPresented: $editingConnection) {
            if let entry { CloudToolConnectionSheet(model: model, entry: entry, connection: connection) }
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: editingAccess)
        .sensoryFeedback(.selection, trigger: editingConnection)
        #endif
    }

    private var access: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(model.agent.name).font(.headline)
                Label(enabled ? "Access enabled" : "Access disabled",
                      systemImage: enabled ? "checkmark.circle.fill" : "minus.circle")
                    .foregroundStyle(enabled ? ClaudeTheme.statusSuccess : Color.secondary)
            }
            Spacer()
            Button("Edit Access") { editingAccess = true }
                .buttonStyle(.bordered)
                .disabled(!enabled && connection != nil && connection?.status != "connected")
        }
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
    }

    private func connectionInfo(_ server: CloudMCPConnection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Label(server.status.replacingOccurrences(of: "_", with: " ").capitalized,
                          systemImage: server.status == "connected" ? "powerplug" : "exclamationmark.triangle")
                        .font(.headline)
                    if let entry {
                        Text("\(entry.transport.uppercased()) · \(entry.authenticationLabel)")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let entry {
                    Button(entry.authType == "oauth" ? "Sign In Again…" : "Edit Connection…") {
                        editingConnection = true
                    }
                    .buttonStyle(.bordered)
                }
            }
            if let error = server.lastError, server.status != "connected" {
                Text(error).foregroundStyle(.secondary)
            }
        }
    }
}

extension CloudMCPMarketplaceEntry {
    var authenticationLabel: String {
        switch authType {
        case "oauth": "OAuth"
        case "api_key": "API key"
        case "bearer": "Bearer token"
        case "custom_headers": "Custom headers"
        default: "None"
        }
    }
}

private struct CloudToolAccessSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: CloudToolsModel
    let connection: CloudMCPConnection?
    let title: String
    @State var enabled: Bool
    @State private var action = CloudToolAction()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Allow access", isOn: $enabled)
                } header: {
                    Text(title)
                } footer: {
                    Text("This changes access for \(model.agent.name) only.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Access")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        action.run("Saving access…") {
                            try await model.saveAccess(enabled, connection: connection)
                            dismiss()
                        }
                    }
                }
            }
        }
        .modifier(CloudToolActionPresentation(action: action))
    }
}

@Observable
final class CloudToolAction {
    var status: String?
    var error: String?
    var saved = false

    func run(_ title: String, operation: @escaping @MainActor () async throws -> Void) {
        guard status == nil else { return }
        status = title
        Task {
            defer { status = nil }
            do {
                try await operation()
                saved = true
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct CloudToolActionPresentation: ViewModifier {
    let action: CloudToolAction

    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .frame(minWidth: 460, idealWidth: 510, maxWidth: .infinity,
                   minHeight: 400, idealHeight: 500, maxHeight: .infinity)
            #else
            .sensoryFeedback(.success, trigger: action.saved)
            .sensoryFeedback(.error, trigger: action.error) { _, value in value != nil }
            #endif
            .disabled(action.status != nil)
            .interactiveDismissDisabled(action.status != nil)
            .overlay {
                if let status = action.status {
                    ProgressView(status).padding(22).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .alert("Couldn’t Update Tools", isPresented: Binding(
                get: { action.error != nil }, set: { if !$0 { action.error = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(action.error ?? "") }
    }
}
