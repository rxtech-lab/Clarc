import AuthenticationServices
import RxCodeCore
import SwiftUI

struct CloudToolConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var browser
    let model: CloudToolsModel
    let entry: CloudMCPMarketplaceEntry
    let connection: CloudMCPConnection?
    @State private var action = CloudToolAction()
    @State private var label: String
    @State private var secret = ""
    @State private var values: [String: String] = [:]
    @State private var clientID: String
    @State private var replace = false
    @State private var showSettings: Bool

    init(model: CloudToolsModel, entry: CloudMCPMarketplaceEntry, connection: CloudMCPConnection?) {
        self.model = model
        self.entry = entry
        self.connection = connection
        _label = State(initialValue: connection?.label ?? entry.title)
        let config = entry.authConfig?.oauth
        _clientID = State(initialValue: config?.clientId ?? "")
        _showSettings = State(initialValue: config?.mode == "static" && (config?.clientId ?? "").isEmpty)
    }

    private var oauth: Bool { entry.authType == "oauth" }
    private var canSubmit: Bool {
        guard (1...120).contains(label.trimmingCharacters(in: .whitespacesAndNewlines).count) else { return false }
        if ["api_key", "bearer"].contains(entry.authType), secret.isEmpty { return false }
        if oauth, entry.authConfig?.oauth?.mode == "static", clientID.isEmpty { return false }
        return entry.fields.allSatisfy { !$0.required || values[$0.id]?.isEmpty == false }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Connection name", text: $label)
                    if let url = entry.config?.url {
                        Text(url).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } header: {
                    Text(entry.title)
                } footer: {
                    if connection == nil {
                        Text("Connect to your Flowcy account, then choose Edit Access to enable this server for \(model.agent.name).")
                    } else {
                        Text("This connection is shared by every agent you’ve granted access to. Re-enter any required credentials.")
                    }
                }

                if entry.authType != "none" || !entry.fields.isEmpty {
                    Section(entry.authenticationLabel) {
                        credentials
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(connection == nil ? "Connect Server" : "Edit Connection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(oauth ? "Sign In" : "Connect") {
                        if connection != nil { replace = true }
                        else { connect() }
                    }
                    .disabled(!canSubmit)
                    .confirmationDialog("Replace this account connection?", isPresented: $replace, titleVisibility: .visible) {
                        Button("Replace Connection", role: .destructive) { connect() }
                    } message: {
                        Text("This replaces credentials for all agents using this connection.")
                    }
                }
            }
        }
        .modifier(CloudToolActionPresentation(action: action))
    }

    @ViewBuilder private var credentials: some View {
        let config = entry.authConfig
        if let instructions = config?.instructions ?? config?.apiKey?.instructions ?? config?.bearer?.instructions {
            MarkdownContentView(text: instructions)
        }
        if oauth {
            Text("Sign in through your browser. Flowcy receives an access token. Sign in again when it expires.")
            DisclosureGroup("OAuth settings", isExpanded: $showSettings) {
                TextField("Client ID", text: $clientID)
                Text("Callback: \(MCPOAuthFlow.redirectURI)").font(.caption).textSelection(.enabled)
            }
        } else if ["bearer", "api_key"].contains(entry.authType) {
            SecureField(entry.authenticationLabel, text: $secret)
            if let raw = config?.apiKey?.keyUrl ?? config?.bearer?.keyUrl,
               let url = URL(string: raw), url.scheme == "https" {
                Link("Get credentials", destination: url)
            }
        }
        ForEach(entry.fields) { field in
            let name = field.required ? field.label : "\(field.label) (optional)"
            let value = Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 })
            if field.secret { SecureField(name, text: value) }
            else { TextField(name, text: value) }
            if let description = field.description { MarkdownContentView(text: description) }
        }
    }

    private struct ConnectionFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func connect() {
        action.run(oauth ? "Signing in…" : "Connecting…") {
            var credential = secret.isEmpty ? nil : secret
            if oauth {
                let flow = MCPOAuthFlow()
                let authorization = try await flow.beginCloud(entry: entry, clientID: clientID)
                do {
                    let callback = try await browser.authenticate(
                        using: authorization.url, callback: .customScheme("rxcode"),
                        preferredBrowserSession: .ephemeral, additionalHeaderFields: [:]
                    )
                    credential = try await flow.redeem(authorization, callback: callback).accessToken
                } catch ASWebAuthenticationSessionError.canceledLogin {
                    throw CancellationError()
                }
                action.status = "Verifying connection…"
            }
            try Task.checkCancellation()
            let result = try await model.api.connectMCP(entry: entry, label: label, secret: credential, values: values)
            model.didConnect(result)
            guard result.status == "connected" else {
                throw ConnectionFailure(message: result.lastError ?? "Flowcy could not verify this server.")
            }
            dismiss()
        }
    }
}
