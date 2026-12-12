import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct CloudAgentMCPView: View {
    @Environment(\.dismiss) private var dismiss
    let agent: CloudAgentContact
    let api: CloudAgentClient
    var onUpdated: () async -> Void = {}

    var body: some View {
        NavigationStack {
            CloudToolsMarketplace(agent: agent, api: api, onUpdated: onUpdated)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .frame(minWidth: 760, idealWidth: 870, maxWidth: .infinity,
               minHeight: 560, idealHeight: 640, maxHeight: .infinity)
    }
}
