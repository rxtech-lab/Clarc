import RxCodeCore
import SwiftUI

struct CloudAgentSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var setup: CloudAgentSetup?
    @State private var selected: CloudAgentSetup.Step?
    @State private var revision = 0
    @State private var updating = false
    @State private var failed = false
    @State var agent: CloudAgentContact
    let api: CloudAgentClient
    let onUpdated: () async -> Void

    private var skipKey: String { "cloudSetup.skipped.\(agent.userId ?? "").\(agent.id)" }

    var body: some View {
        CloudProfileSheet(title: "Agent Setup", action: action) {
            Group {
                if let setup {
                    if setup.steps.isEmpty {
                        ContentUnavailableView("No setup steps", systemImage: "checklist")
                    } else {
                        VStack(spacing: 0) {
                            summary(setup.summary)
                            ScrollView {
                                VStack(spacing: 10) {
                                    ForEach(setup.steps) { step in
                                        row(step, isNext: step.id == setup.summary.nextStepId)
                                    }
                                }
                                .padding(.horizontal, 22)
                                .padding(.vertical, 12)
                            }
                        }
                    }
                } else if failed {
                    ContentUnavailableView {
                        Label("Setup unavailable", systemImage: "icloud.slash")
                    } actions: {
                        Button("Retry") { revision += 1 }
                    }
                } else {
                    ProgressView("Checking setup…")
                }
            }
            .disabled(updating)
            .overlay {
                if updating {
                    ProgressView("Updating setup…")
                        .padding(22)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .shadow(radius: 8)
                }
            }
            .toolbar {
                ToolbarItem {
                    Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }
                        .disabled(updating)
                        .help("Refresh setup")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: revision) {
            failed = false
            updating = setup != nil
            do {
                repeat {
                    let skipped = UserDefaults.standard.stringArray(forKey: skipKey) ?? []
                    let result = try await api.setup(agentId: agent.id, skipped: skipped)
                    try Task.checkCancellation()
                    setup = result
                    updating = false
                    guard result.steps.contains(where: { $0.state == "waiting" || $0.state == "loading" }) else { break }
                    try await Task.sleep(for: .seconds(8))
                } while !Task.isCancelled
            } catch {
                guard !Task.isCancelled else { return }
                updating = false
                failed = true
                action.error = error.localizedDescription
            }
        }
        .sheet(item: $selected, onDismiss: { revision += 1 }) { step in
            switch step.destination {
            case "profile": CloudAgentProfileEditor(agent: agent, api: api, onSaved: refresh, fromSetup: true)
            case "mailbox": CloudAgentMailboxView(agent: agent, api: api, onUpdated: refresh)
            case "tools": CloudAgentMCPView(agent: agent, api: api, onUpdated: refresh)
            case "avatar": AgentAvatarStudio(cloud: agent, api: api, onUpdated: refresh)
            default: EmptyView()
            }
        }
    }

    private func summary(_ summary: CloudAgentSetup.Summary) -> some View {
        HStack(spacing: 16) {
            DesktopCloudAgentAvatar(contact: agent, api: api, size: 60)
            VStack(spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(agent.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .help(agent.name)
                    DesktopCloudTag()
                    Spacer()
                    Text("\(summary.completed) of \(summary.total) complete")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                HStack(spacing: 5) {
                    ForEach(0..<max(0, summary.total), id: \.self) { index in
                        Capsule().fill(index < summary.completed ? ClaudeTheme.accent : Color.secondary.opacity(0.2))
                    }
                }
                .frame(height: 6)
                .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 26)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    private func row(_ step: CloudAgentSetup.Step, isNext: Bool) -> some View {
        let tint = statusColor(step.state)
        return HStack(spacing: 14) {
            Image(systemName: destinationIcon(step.destination))
                .font(.title3)
                .foregroundStyle(isNext ? ClaudeTheme.accentText : Color.secondary)
                .frame(width: 38, height: 38)
                .background(isNext ? ClaudeTheme.accentSubtle : Color.secondary.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(step.title).font(.headline)
                    if step.optional == true {
                        Text("Optional").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(step.description)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Label(step.statusLabel, systemImage: icon(for: step.state))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(tint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 8) {
                if isNext {
                    stepAction(step).buttonStyle(ClaudeAccentButtonStyle())
                } else {
                    stepAction(step).buttonStyle(.bordered)
                }
                if step.canSkip == true || step.canRestore == true {
                    Button(step.canRestore == true ? "Undo Skip" : "Skip") {
                        var ids = Set(UserDefaults.standard.stringArray(forKey: skipKey) ?? [])
                        if step.canRestore == true { ids.remove(step.id) } else { ids.insert(step.id) }
                        UserDefaults.standard.set(Array(ids), forKey: skipKey)
                        revision += 1
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .font(.callout)
                }
            }
            .frame(minWidth: 72)
        }
        .cloudSettingsCard(highlighted: isNext)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func stepAction(_ step: CloudAgentSetup.Step) -> some View {
        if ["profile", "mailbox", "tools", "avatar"].contains(step.destination) {
            Button(step.action) { selected = step }
                .accessibilityLabel("\(step.action) — \(step.title)")
        } else {
            Link(destination: fallbackURL(step)) {
                Label(step.action, systemImage: "arrow.up.right")
            }
        }
    }

    private func destinationIcon(_ destination: String) -> String {
        switch destination {
        case "profile": "person.text.rectangle"
        case "mailbox": "envelope"
        case "tools": "wrench.and.screwdriver"
        case "avatar": "person.crop.square"
        default: "globe"
        }
    }

    private func statusColor(_ state: String) -> Color {
        switch state {
        case "done": ClaudeTheme.statusSuccess
        case "attention": ClaudeTheme.statusWarning
        case "waiting", "loading": ClaudeTheme.accentText
        default: .secondary
        }
    }

    private func fallbackURL(_ step: CloudAgentSetup.Step) -> URL {
        let base = CloudAgentClient.defaultBaseURL
        guard let path = step.fallbackPath, path.hasPrefix("/"),
              let url = URL(string: path, relativeTo: base)?.absoluteURL,
              url.host == base.host, url.scheme == base.scheme else { return base }
        return url
    }

    private func icon(for state: String) -> String {
        switch state {
        case "done": "checkmark.circle.fill"
        case "attention": "exclamationmark.triangle"
        case "waiting", "loading": "clock"
        case "skipped": "forward.circle"
        default: "circle"
        }
    }

    private func refresh() async {
        if let latest = try? await api.getAgent(agentId: agent.id) { agent = latest }
        await onUpdated()
    }
}

struct FlowcyToolsSection: View {
    @Binding var enabled: Bool
    let api: CloudAgentClient

    var body: some View {
        Section {
            Toggle("Default Flowcy Tools", isOn: $enabled)
            NavigationLink("Browse Flowcy Tools") { FlowcyToolsCatalogView(api: api) }
        } footer: {
            Text("Allow this agent to use your Flowcy account for actions including sending email, updating tasks and managing GitHub work.")
        }
    }
}

struct FlowcyToolsCatalogView: View {
    let api: CloudAgentClient
    @State private var catalog: FlowcyToolCatalog?
    @State private var error: String?
    @State private var revision = 0

    var body: some View {
        Group {
            if let catalog {
                List(catalog.categories, id: \.label) { category in
                    DisclosureGroup(category.label) {
                        ForEach(category.tools, id: \.name) { tool in
                            VStack(alignment: .leading) {
                                Text(tool.name).font(.headline.monospaced())
                                Text(tool.summary).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            } else if let error {
                ContentUnavailableView {
                    Label("Tools unavailable", systemImage: "icloud.slash")
                } description: { Text(error) } actions: { Button("Retry") { revision += 1 } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Flowcy Tools")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: revision) {
            error = nil
            do { catalog = try await api.flowcyTools() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
