import RxCodeCore
import SwiftUI

/// Who may use each tool of an MCP server when agents work for the user.
struct MCPToolAccessSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let server: MCPServerInfo
    @State private var tools: [MCPTool]?
    @State private var access: [String: MCPToolAccess] = [:]
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Group {
                if let tools, !tools.isEmpty {
                    Form {
                        Section {
                            ForEach(tools, id: \.name) { tool in
                                Picker(selection: binding(tool.name)) {
                                    ForEach(MCPToolAccess.allCases) { Text($0.displayName).tag($0) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: tool.name)
                                        if let description = tool.description, !description.isEmpty {
                                            Text(verbatim: description).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                }
                            }
                        } footer: {
                            Text("Helpers do the work, so tools start there. Mark a tool that messages or calls you so that only an agent itself can use it. Before a call, RxCode checks your calendar and sends a message instead if you’re busy. This doesn’t change threads you run yourself.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .formStyle(.grouped)
                } else if tools == nil {
                    ProgressView("Connecting to \(server.name)…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        loadError == nil ? "No Tools" : "Could Not Connect", systemImage: "wrench.and.screwdriver",
                        description: Text(verbatim: loadError ?? String(localized: "This server offers no tools."))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Agent Access: \(server.name)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(saving || tools?.isEmpty != false)
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 480, idealHeight: 600, maxHeight: .infinity)
        .overlay { if saving { PetActionStatusOverlay(message: String(localized: "Saving…")).allowsHitTesting(false) } }
        .alert("Could Not Save", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: saveError ?? "") }
        .task { await load() }
    }

    private func binding(_ name: String) -> Binding<MCPToolAccess> {
        Binding(get: { access[name] ?? .helperWork }, set: { access[name] = $0 })
    }

    private func load() async {
        access = (try? await state.mcp.toolAccess(name: server.name)) ?? [:]
        let result = await state.mcp.probe(info: server)
        loadError = result.ok ? nil : result.error
        tools = result.tools
    }

    private func save() {
        saving = true
        Task {
            do {
                try await state.mcp.setToolAccess(name: server.name, access)
                if access.values.contains(.call) { await MacCalendarAvailability.shared.requestAccess() }
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
            saving = false
        }
    }
}
