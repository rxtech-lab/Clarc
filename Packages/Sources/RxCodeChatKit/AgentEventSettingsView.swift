import RxCodeCore
import SwiftUI

/// Both Mac hooks and Flowcy sources use this row and its stable accessibility ID.
public struct AgentEventToggle: View {
    let name: String
    let title: String
    let summary: String
    let symbol: String
    let tint: Color
    let enabled: Binding<Bool>

    public init(name: String, title: String, summary: String, symbol: String,
                tint: Color = .accentColor, enabled: Binding<Bool>) {
        self.name = name
        self.title = title
        self.summary = summary
        self.symbol = symbol
        self.tint = tint
        self.enabled = enabled
    }

    public var body: some View {
        Toggle(isOn: enabled) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(summary).font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: symbol).foregroundStyle(tint).frame(width: 20)
            }
        }
        .accessibilityIdentifier("agent-event-\(name)")
    }
}

public struct CloudAgentEventsView: View {
    let agent: CloudAgentContact
    let api: CloudAgentClient
    @State private var settings: CloudAgentEventSettings?
    @State private var saving = false
    @State private var error: String?
    @State private var revision = 0
    @State private var showWebhook = false

    public init(agent: CloudAgentContact, api: CloudAgentClient) {
        self.agent = agent
        self.api = api
    }

    public var body: some View {
        Group {
            if let settings {
                Form {
                    Section {
                        source("github_pull_request", "Pull Requests", "Pull request updates from connected GitHub installations.", "arrow.triangle.pull")
                        source("github_issue", "Issues", "Issue updates from connected GitHub installations.", "exclamationmark.circle")
                        source("email_received", "Incoming Email", "Messages sent to this agent’s inbox.", "envelope")
                        source("webhook", "Webhook", "Events sent to this agent’s webhook URL.", "network")
                    } footer: {
                        Text("\(agent.name) groups updates into a digest in your direct chat.")
                    }
                    Section {
                        Picker("Digest interval", selection: binding(\.intervalMinutes, in: settings)) {
                            ForEach([1, 5, 15, 30], id: \.self) { minutes in
                                Text("\(minutes) min").tag(minutes)
                            }
                        }
                        Toggle("Automatically reply to email senders", isOn: binding(\.autoReplyToEmail, in: settings))
                    }
                    if settings.sources.contains("webhook") {
                        Section {
                            Button("Manage Webhook…") { showWebhook = true }
                        }
                    }
                }
                .formStyle(.grouped)
                .disabled(saving)
            } else if error != nil {
                ContentUnavailableView {
                    Label("Unable to Load Events", systemImage: "bell.slash")
                } description: { Text(error ?? "") } actions: {
                    Button("Retry") { revision += 1 }
                }
            } else {
                ProgressView("Loading events…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Events")
        .task(id: revision) {
            error = nil
            do { settings = try await api.eventSettings(agentId: agent.id) }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .alert("Could Not Change Event", isPresented: Binding(
            get: { settings != nil && error != nil }, set: { if !$0 { error = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(error ?? "") }
        .overlay {
            if saving {
                ProgressView("Saving…").padding().background(.regularMaterial, in: .rect(cornerRadius: 16))
            }
        }
        .sheet(isPresented: $showWebhook) {
            EventWebhookSheet(api: api, agentID: agent.id, hasToken: settings?.hasWebhookToken == true) {
                settings?.hasWebhookToken = true
            }
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: showWebhook)
        .sensoryFeedback(.success, trigger: settings) { old, new in old != nil && old != new }
        .sensoryFeedback(.error, trigger: error) { _, new in new != nil }
        #endif
    }

    private func source(_ name: String, _ title: LocalizedStringResource,
                        _ summary: LocalizedStringResource, _ symbol: String) -> some View {
        AgentEventToggle(name: name, title: String(localized: title), summary: String(localized: summary),
                         symbol: symbol, enabled: Binding(
            get: { settings?.sources.contains(name) == true },
            set: { enabled in
                update { draft in
                    draft.sources.removeAll { $0 == name }
                    if enabled { draft.sources.append(name) }
                }
            }
        ))
    }

    private func binding<T>(_ key: WritableKeyPath<CloudAgentEventSettings, T>,
                            in snapshot: CloudAgentEventSettings) -> Binding<T> {
        Binding(get: { snapshot[keyPath: key] }, set: { value in update { $0[keyPath: key] = value } })
    }

    private func update(_ change: (inout CloudAgentEventSettings) -> Void) {
        guard !saving, var draft = settings else { return }
        change(&draft)
        guard draft != settings else { return }
        saving = true
        Task {
            defer { saving = false }
            do { settings = try await api.saveEventSettings(agentId: agent.id, settings: draft) }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct EventWebhookSheet: View {
    @Environment(\.dismiss) private var dismiss
    let api: CloudAgentClient
    let agentID: String
    let hasToken: Bool
    let onCreated: () -> Void
    @State private var token: String?
    @State private var confirming = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(api.eventWebhookURL(agentId: agentID).absoluteString).textSelection(.enabled)
                } header: { Text("Webhook URL") } footer: {
                    Text("POST a JSON object with a bearer token and an X-Delivery-ID header. Reuse the delivery ID when retrying.")
                }
                if let token {
                    Section("Copy this token before closing") {
                        Text(token).textSelection(.enabled).privacySensitive()
                    }
                } else {
                    Button(hasToken ? "Replace Webhook Token…" : "Create Webhook Token") {
                        if hasToken { confirming = true } else { createToken() }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Webhook")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .disabled(saving)
            .overlay {
                if saving { ProgressView("Creating token…").padding().background(.regularMaterial, in: .rect(cornerRadius: 16)) }
            }
            .confirmationDialog("Replace webhook token?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Replace Token", role: .destructive) { createToken() }
            } message: { Text("Senders will need the new token for future deliveries.") }
            .alert("Could Not Create Token", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(error ?? "") }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360, maxHeight: .infinity)
        #else
        .sensoryFeedback(.success, trigger: token != nil)
        .sensoryFeedback(.error, trigger: error != nil)
        #endif
    }

    private func createToken() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                token = try await api.rotateEventWebhookToken(agentId: agentID)
                onCreated()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// Shared destination for the two Notification Settings screens.
public struct AgentEventDirectory<LocalRows: View>: View {
    let api: CloudAgentClient?
    let hasLocalAgents: Bool
    let localRows: () -> LocalRows
    @State private var contacts: [CloudAgentContact] = []
    @State private var error: String?
    @State private var loading = true
    @State private var revision = 0

    public init(api: CloudAgentClient?, hasLocalAgents: Bool, @ViewBuilder localRows: @escaping () -> LocalRows) {
        self.api = api
        self.hasLocalAgents = hasLocalAgents
        self.localRows = localRows
    }

    public var body: some View {
        Group {
            if !hasLocalAgents && contacts.isEmpty && !loading && error == nil {
                ContentUnavailableView("No Agents", systemImage: "sparkles",
                                       description: Text("Create an agent to choose the events it follows."))
            } else {
                Form {
                    if hasLocalAgents { Section("Local") { localRows() } }
                    if let api, loading || error != nil || !contacts.isEmpty {
                        Section("Cloud") {
                            if loading {
                                ProgressView("Loading agents…")
                            } else if let error {
                                Text(error).foregroundStyle(.secondary)
                                Button("Retry") { revision += 1 }
                            } else {
                                ForEach(contacts) { agent in
                                    NavigationLink {
                                        CloudAgentEventsView(agent: agent, api: api).navigationTitle(agent.name)
                                    } label: {
                                        Label(agent.name, systemImage: "icloud")
                                    }
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Agent Events")
        .task(id: revision) {
            loading = true
            error = nil
            defer { loading = false }
            guard let api else { return }
            do { contacts = try await api.contacts().contacts.filter { $0.allows(.events) } }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
