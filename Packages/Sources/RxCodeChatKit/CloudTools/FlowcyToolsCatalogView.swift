import RxCodeCore
import SwiftUI

public struct FlowcyToolsCatalogView: View {
    let api: CloudAgentClient
    @State private var catalog: FlowcyToolCatalog?
    @State private var error: String?
    @State private var revision = 0

    public init(api: CloudAgentClient) { self.api = api }

    public var body: some View {
        Group {
            if let catalog {
                List(catalog.categories, id: \.label) { category in
                    DisclosureGroup(category.label) {
                        ForEach(category.tools, id: \.name) { tool in
                            VStack(alignment: .leading) {
                                Text(tool.name).font(.headline.monospaced())
                                MarkdownContentView(text: tool.summary).foregroundStyle(.secondary)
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
